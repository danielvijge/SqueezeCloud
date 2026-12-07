package Plugins::SqueezeCloud::Plugin;

# Plugin to stream audio from SoundCloud streams
#
# Released under GNU General Public License version 2 (GPLv2)
#
# Written by David Blackman (first release),
#   Robert Gibbon (improvements),
#   Daniel Vijge (improvements),
#   Robert Siebert (improvements),
#   KwarkLabs (major SoundCloud API changes)
#
# See file LICENSE for full license details

use strict;
use utf8;
use Encode;

use vars qw(@ISA);

use URI::Escape;
use JSON::XS qw(decode_json);
use LWP::UserAgent;
use File::Spec::Functions qw(:ALL);
use List::Util qw(min max);
use POSIX qw(strftime);

use Slim::Utils::Strings qw(string cstring);
use Slim::Utils::Prefs;
use Slim::Utils::Log;
use Plugins::SqueezeCloud::Oauth2;

# Defines the timeout in seconds for a http request
use constant HTTP_TIMEOUT => 15;

# The default number of items to fetch in one API call
use constant API_DEFAULT_ITEMS_COUNT => 50;

# The maximum value that should be fetched via the API.
# It is not advisable to increase this value.
use constant API_MAX_ITEMS => 200;

# Which URLs should we catch when pasted into the "Tune In URL" field? Support main domain and all possible subdomains,
# except feeds.soundcloud.com which can be handled by the Lyrion's native podcast plugin
use constant PAGE_URL_REGEXP => qr{^https?://(?!feeds\.)((\S)+\.)?soundcloud\.com/};

use constant META_CACHE_TTL => 86400 * 30; # 24 hours x 30 = 30 days

use IO::Socket::SSL;
IO::Socket::SSL::set_defaults(
	SSL_verify_mode => Net::SSLeay::VERIFY_NONE()
) if preferences('server')->get('insecureHTTPS');

my $log;
my $compat;
my $cache = Slim::Utils::Cache->new('squeezecloud');
my $prefix = 'sc:';

# This is the entry point in the script
BEGIN {
	# Initialize the logging
	$log = Slim::Utils::Log->addLogCategory({
		'category'     => 'plugin.squeezecloud',
		'defaultLevel' => 'WARN',
		'description'  => string('PLUGIN_SQUEEZECLOUD'),
	});

	# Always use OneBrowser version of XMLBrowser by using server or packaged
	# version included with plugin
	if (exists &Slim::Control::XMLBrowser::findAction) {
		$log->info("using server XMLBrowser");
		require Slim::Plugin::OPMLBased;
		push @ISA, 'Slim::Plugin::OPMLBased';
	} else {
		$log->info("using packaged XMLBrowser: Slim76Compat");
		require Slim76Compat::Plugin::OPMLBased;
		push @ISA, 'Slim76Compat::Plugin::OPMLBased';
		$compat = 1;
	}
}

# Get the data related to this plugin and preset certain variables with
# default values in case they are not set
my $prefs = preferences('plugin.squeezecloud');
$prefs->init({ refresh_token => "" });

# This is called when squeezebox server loads the plugin.
# It is used to initialize variables and the like.
sub initPlugin {
	$log->debug('initPlugin started.');
	my $class = shift;

	# Initialize the plugin with the given values. The 'feed' is the first
	# method called. The available menu entries will be shown in the new
	# menu entry 'soundcloud'.
	$class->SUPER::initPlugin(
		feed   => \&toplevel,
		tag    => 'squeezecloud',
		menu   => 'radios',
		is_app => $class->can('nonSNApps') ? 1 : undef,
		weight => 10,
	);

	if (!$::noweb) {
		require Plugins::SqueezeCloud::Settings;
		Plugins::SqueezeCloud::Settings->new;
	}

	Slim::Formats::RemoteMetadata->registerProvider(
		match => qr/soundcloud\.com/,
		func => \&metadata_provider,
	);

	Slim::Player::ProtocolHandlers->registerHandler(
		soundcloud => 'Plugins::SqueezeCloud::ProtocolHandler'
	);

	Slim::Player::ProtocolHandlers->registerURLHandler(
		PAGE_URL_REGEXP() => 'Plugins::SqueezeCloud::ProtocolHandler'
	) if Slim::Player::ProtocolHandlers->can('registerURLHandler');

	Slim::Menu::TrackInfo->registerInfoProvider( soundcloudinfo => (
		func => \&_trackInfoHandler,
		after => 'remotetitle'
	));

	$log->debug('initPlugin ended.');
}

# Called when the plugin is stopped
sub shutdownPlugin {
	$log->debug('shutdownPlugin started.');
	my $class = shift;
}

# Returns the name to display on the squeezebox
sub getDisplayName { 'PLUGIN_SQUEEZECLOUD' }

# Returns the default metadata for the track which is specified by the URL.
# In this case only the track title that will be returned.
sub defaultMeta {
	$log->debug('defaultMeta started.');
	my ( $client, $url ) = @_;

	return {
		title => Slim::Music::Info::getCurrentTitle($url)
	};

	$log->debug('defaultMeta ended.');
}

# Extracts the available metadata for a tracks from the JSON data. The data
# is cached and then returned to be presented to the user.
sub _makeMetadata {
	$log->debug('_makeMetadata started.');
	my ($client, $json, $args) = @_;

	# this is ugly... for whatever reason the EN/Classic skins can't handle tracks with an items element
	# The protocol handler cannot handle tracks with an item element either...
	my $simpleTracks = ($args->{params} && (($args->{params}->{isWeb} && preferences('server')->get('skin')=~ /Classic|EN/i) || $args->{params}->{isProtocolHandler})) ? 1 : 0;

	my $isFromCache = ($args->{params} && $args->{params}->{isFromCache});

	# Get the icon from the artwork_url.
	# Get the 500x500 high quality version, as specified in SoundCloud API.
	my $icon = "";
	if (defined $json->{'artwork_url'}) {
		$icon = $json->{'artwork_url'};
		$icon =~ s/-large/-t500x500/g;
	}

	my $DATA = {
		urn => $json->{'urn'},
		duration => $json->{'duration'} / 1000,
		name => $json->{'title'},
		title => $json->{'title'},
		artist => _getArtist($json),
		album => "SoundCloud",
		play => "soundcloud://" . $json->{'urn'},
		#url  => $json->{'permalink_url'},
		#link => "soundcloud://" . $json->{'urn'},
		bitrate => '160kbps',
		bpm => (int($json->{'bpm'}) > 0 ? int($json->{'bpm'}) : ''),
		type => 'AAC (SoundCloud)',
		icon => $icon,
		image => $icon,
		cover => $icon,
		year => _getYear($json),
		on_select => 'play',
		genre => $json->{'genre'},
	};
	
	if (!$simpleTracks) {
		$log->debug('Use more advanced menu for track');
		my $year = _getYear($json);
		my $duration = _formatDuration($json);
		# line1 and line2 are used in browse view
		# artist and title are used in the now playing and playlist views
		$DATA->{'line1'} = $json->{'title'} . ' (' . $duration . ')';
		$DATA->{'line2'} = $json->{'user'}->{'username'} . ( $year ? ' (' . $year . ')' : '');
		$DATA->{'title'} = $json->{'title'} . ' (' . $duration . ')';
		$DATA->{'items'} = _advancedMenuItems($client, $json, 1);
		$DATA->{'playall'} = 0;
		$DATA->{'passthrough'} = [{
			track_urn => $json->{'urn'}
		}];
	}

	if (!$isFromCache) {
		# Re-write the cache data here to reset TTL but also because it might not be complete and it might have changed.
		_cacheWriteTrack($json);
	}

	$log->debug('_makeMetadata ended.');

	return \%$DATA;
}

sub _formatDuration {
	my ( $json ) = @_;
	if ($json->{'duration'}) {
		my $duration = $json->{'duration'} / 1000;
		return sprintf('%s:%02s', int($duration / 60), int($duration % 60));
	}
}

sub _getYear {
	my ( $json ) = @_;
	my $year;
	if (int($json->{'release_year'}) > 0) {
		return int($json->{'release_year'});
	} elsif ($json->{'created_at'}) {
		return substr $json->{'created_at'}, 0, 4;
	}
}

sub _getArtist {
	my ( $json ) = @_;
	return $json->{'metadata_artist'} || $json->{'user'}->{'username'} || '';
}

sub _advancedMenuItems {
	$log->debug('_advancedMenuItems started.');
	my ( $client, $json, $fromMakeMetaData ) = @_;

	my $trackinfo = [];

	my $artist =  _getArtist($json);
	my $duration = _formatDuration($json);
	my $year = _getYear($json);

	# fromMakeMetaData is passed from _makeMetaData(). When passes from that function
	# all items are added to the list. When this function is called from _trackInfoHandler()
	# only some items are added, as the default track info already adds a lot of these items
	# and there should be no duplicates.
	if ($fromMakeMetaData) {
		push @$trackinfo, {
			name => cstring($client, 'TITLE') . cstring($client, 'COLON') . ' ' . $json->{'title'},
			type => 'text',
		} if $json->{'title'};

		push @$trackinfo, {
			name => cstring($client, 'ARTIST') . cstring($client, 'COLON') . ' ' . $artist,
			type => 'text',
		} if $artist;

		push @$trackinfo, {
			name => cstring($client, 'LENGTH') . cstring($client, 'COLON') . ' ' . $duration,
			type => 'text',
		} if $duration;
	
		push @$trackinfo, {
			name => cstring($client, 'YEAR') . cstring($client, 'COLON') . ' ' . $year,
			type => 'text',
		} if $year;

		push @$trackinfo, {
			name => cstring($client, 'GENRE') . cstring($client, 'COLON') . ' ' . $json->{'genre'},
			type => 'text',
		} if $json->{'genre'};

		push @$trackinfo, {
			name => cstring($client, 'BPM') . cstring($client, 'COLON') . ' ' . $json->{'bpm'},
			type => 'text',
		} if $json->{'bpm'};

		push @$trackinfo, {
			name => cstring($client, 'TYPE') . cstring($client, 'COLON') . ' AAC (SoundCloud)',
			type => 'text',
		};

		push @$trackinfo, {
			name => cstring($client, 'BITRATE') . cstring($client, 'COLON') . ' 160' . cstring($client, 'KBPS'),
			type => 'text',
		};
	}

	push @$trackinfo, {
		name => cstring($client, 'DESCRIPTION'),
		items => [
			{
				name => $json->{'description'},
				type => 'text',
			}
		]
	} if $json->{'description'};

	# It is a requirement of the SoundCloud API Terms to include this link.
	push @$trackinfo, {
		name => string('PLUGIN_SQUEEZECLOUD_LINK') . cstring($client, 'COLON') . ' ' . $json->{'permalink_url'},
		weblink => $json->{'permalink_url'},
		type => 'text',
	} if $json->{'permalink_url'};

	push @$trackinfo, {
		type => 'link',
		name => cstring($client, 'PLUGIN_SQUEEZECLOUD_CHANNEL') . cstring($client, 'COLON') . ' ' . $json->{'user'}->{'username'},
		url  => \&tracksHandler,
		passthrough => [ { uid => $json->{'user'}->{'urn'}, type => 'friend', parser => \&_parseFriend } ]
	} if $json->{'user'}->{'urn'};

	push @$trackinfo, {
		type => 'link',
		name => string('PLUGIN_SQUEEZECLOUD_RELATED'),
		url  => \&tracksHandler,
		passthrough => [ { urn => $json->{'urn'}, type => 'related', parser => \&_parseTracks } ]
	} if $json->{'user'}->{'urn'};

	push @$trackinfo, {
		name => string('PLUGIN_SQUEEZECLOUD_LABEL') . cstring($client, 'COLON') . ' ' . $json->{'label_name'},
		type => 'text',
	} if $json->{'label_name'};

	if ($json->{'release_year'} && $json->{'release_month'} && $json->{'release_day'}) {
		my $releaseDate = Slim::Utils::DateTime::longDateF(Date::Parse::str2time("$json->{'release_year'}-$json->{'release_month'}-$json->{'release_day'}"));
		push @$trackinfo, {
			name => string('PLUGIN_SQUEEZECLOUD_RELEASE_DATE') . cstring($client, 'COLON') . ' ' . $releaseDate,
			type => 'text',
		};
	}

	push @$trackinfo, {
		name => string('PLUGIN_SQUEEZECLOUD_LICENCE') . cstring($client, 'COLON') . ' ' . $json->{'license'},
		type => 'text',
	} if $json->{'license'};

	$log->debug('_advancedMenuItems ended.');
	return $trackinfo;
}

sub _trackInfoHandler {
	$log->debug('_trackInfoHandler started.');
	my ( $client, $url, $track, $remoteMeta ) = @_;
	return unless $url =~ /^soundcloud/; # no need to add menu items for tracks that are not SoundCloud
	my $items = _advancedMenuItems( $client, _cacheReadTrack($url), 0 );
	$log->debug('_trackInfoHandler ended.');
	return $items;
}

sub _cacheWriteTrack {
	$log->debug('_cacheWriteTrack started.');
	my ($json) = @_;
	$log->debug('_cacheWriteTrack ID: ' . $json->{'urn'});
	$cache->set($json->{'urn'}, $json, META_CACHE_TTL);
	$log->debug('_cacheWriteTrack ended.');
}

sub _cacheReadTrack {
	$log->debug('_cacheReadTrack started.');
	my ($urn) = @_;
	$urn =~ s#soundcloud://##g; # if key accidentally starts with soundcloud:// remove it so only urn is left
	$log->debug("Getting cache for " . $urn);
	$log->debug('_cacheReadTrack ended.');
	return $cache->get($urn);
}

# This method is called when the Slim::Networking::SimpleAsyncHTTP encountered
# an error or no http repsonse was received.
sub _gotMetadataError {
	$log->debug('_gotMetadataError started.');
	my $http   = shift;
	my $client = $http->params('client');
	my $url    = $http->params('url');
	my $error  = $http->error;

	$log->error('Error fetching Web API metadata  from'.$url.' - '.$error);

	$client->master->pluginData( webapifetchingMeta => 0 );

	# To avoid flooding the SoundCloud servers in the case of errors, we just ignore further
	# metadata for this track if we get an error
	my $meta = defaultMeta( $client, $url );
	$meta->{_url} = $url;

	$client->master->pluginData( webapimetadata => $meta );

	$log->debug('_gotMetadataError ended.');
}

# This method is called when the Slim::Networking::SimpleAsyncHTTP
# method has received a http response.
sub _gotMetadata {
	$log->debug('_gotMetadata started.');
	my $http      = shift;
	my $client    = $http->params('client');
	my $url       = $http->params('url');
	my $content   = $http->content;

	# Check if there is an error message from the last eval() operator
	if ( $@ ) {
		$http->error( $@ );
		_gotMetadataError( $http );
		return;
	}

	$client->master->pluginData( webapifetchingMeta => 0 );

	my $json = eval { decode_json($content) };
	my $user_name = $json->{'user'}->{'username'};

	# _gotMetadata is only called from ProtocolHandler and cannot handle track items.
	my $args = { params => {isProtocolHandler => 1}};

	my $DATA = _makeMetadata($client, $json, $args );

	my $stream = Plugins::SqueezeCloud::ProtocolHandler::getStreamURL($json);

	$log->debug('_gotMetadata ended.');

	return;
}

sub fetchMetadata {
	$log->debug('fetchMetadata started.');
	my ( $client, $url ) = @_;

	if ($url =~ /soundcloud\:\/\/(.*)/i) {
		my $resource = 'tracks/' . $1;
		# my $params .= "&filter=streamable";
		my $params .= "";
		my $extras = "linked_partitioning=true&limit=1";
		my $queryUrl = "https://api.soundcloud.com/".$resource."?" . $extras . $params;

		if (Plugins::SqueezeCloud::Oauth2::isAccessTokenExpired()) {
			Plugins::SqueezeCloud::Oauth2::getAccessTokenWithRefreshToken(\&fetchMetadata, @_);
			return;
		}

		# Call the server to fetch the data via the asynchronous http request.
		# The methods are called when a response was received or an error
		# occurred. Additional information to the http call is passed via
		# the hash (third parameter).
		$log->info("SoundCloud API call to ".$queryUrl);
		my $http = Slim::Networking::SimpleAsyncHTTP->new(
			\&_gotMetadata,
			\&_gotMetadataError,
			{
				client     => $client,
				url        => $url,
				timeout    => HTTP_TIMEOUT,
			},
		);

		$http->get($queryUrl, Plugins::SqueezeCloud::Oauth2::getAuthenticationHeaders());
	}

	$log->debug('fetchMetadata ended.');
}

sub _parseTracks {
	$log->debug('_parseTracks started.');
	my ($client, $json) = @_;
	my $menuEntries = [];

	for my $entry (@{$json->{'collection'}}) {
		if ($entry->{'streamable'}) {
			push @$menuEntries, _makeMetadata($client, $entry);
		}
	}

	return $menuEntries;
	$log->debug('_parseTracks ended.');
}

# Main method that is called when the user selects a menu item. It is
# specified in the menu array by the key 'url'. The passthrough array
# contains the additional values that is passed to this method to
# differentiate what shall be done in here.
sub tracksHandler {
	$log->debug('tracksHandler started.');
	my ($client, $callback, $args, $passDict) = @_;

	# Get the index (offset) where to start fetching items
	my $index = ($args->{'index'} || 0); # ie, offset
	my $menu = [];

	# The number of items to fetch, either specified in arguments or the maximum possible.
	my $pageSize = API_DEFAULT_ITEMS_COUNT;
	my $quantity = ''; # placeholder for all, can be overwritten later

	my $searchType = $passDict->{'type'};
	my $searchStr = ($searchType eq 'tags') ? "&tags=" : "&q=";
	my $search = ($passDict->{'search'} || $args->{'search'}) ? $searchStr . URI::Escape::uri_escape_utf8($passDict->{'search'} || $args->{'search'}) : '';

	# The parser is the method that will be called when the
	# server has returned some data in the SimpleAsyncHTTP call.
	my $parser = $passDict->{'parser'} || \&_parseTracks;

	my $params = $passDict->{'params'} || '';

	my $uid = $passDict->{'uid'} || '';
	my $pid = $passDict->{'pid'} || '';

	my $extras = 'access=playable,preview&linked_partitioning=true&limit=' . $pageSize;
	my $resource;

	# Check the given type (defined by the passthrough array). Depending
	# on the type certain URL parameters will be set.
	if ($searchType eq 'playlists') {
		if ($pid eq '') {
			if ($uid ne '') {
				$resource = "users/$uid/playlists";
			}
			else {
				$resource = "me/playlists";
			}
		} else {
			$resource = "playlists/$pid";
		}

	} elsif ($searchType eq 'playlisttracks' && $pid ne '') {
		$resource = "playlists/$pid/tracks";

	} elsif ($searchType eq 'playlistsearch') {
		$resource = "playlists";

	} elsif ($searchType eq 'liked_playlists') {
		$resource = "me/likes/playlists";

	} elsif ($searchType eq 'tracks') {
		$resource = "users/$uid/tracks";

	} elsif ($searchType eq 'related') {
		$quantity = API_MAX_ITEMS;
		my $urn = $passDict->{'urn'} || '';
		$resource = "tracks/$urn/related";

	} elsif ($searchType eq 'favorites') {
		$resource = "users/$uid/likes/tracks";
		if ($uid eq '') {
			$resource = "me/likes/tracks";
		}

	} elsif ($searchType eq 'friends') {
		$resource = "me/followings";

	} elsif ($searchType eq 'users') {
		# Override maximum quantity
		$quantity = API_MAX_ITEMS;
		$resource = "users";

	} elsif ($searchType eq 'friend') {
		$resource = "users/$uid";

	} elsif ($searchType eq 'activities') {
		# Override maximum quantity
		$quantity = API_MAX_ITEMS;
		$resource = "me/activities";

	} else {
		$resource = "tracks";
		# Override maximum quantity
		$quantity = API_MAX_ITEMS;
		# $params .= "&filter=streamable";
		# access parameter only works with a search input
		if ( $args->{'search'} ) {
			$params .= "&access=playable,preview";
		}
	}

	if ($search ne '') {
		$searchType = 'search';
	}
	
	my $queryUrl = "https://api.soundcloud.com/" . $resource . "?" . $extras . $params . $search;

	_getTracks($client, $searchType, $index, $quantity, $queryUrl, $uid, $parser, $callback, $menu);

	$log->debug('tracksHandler ended.');
}

sub _getTracks {
	$log->debug('_getTracks started.');
	my ($client, $searchType, $index, $quantity, $queryUrl, $uid, $parser, $callback, $menu) = @_;

	if (Plugins::SqueezeCloud::Oauth2::isAccessTokenExpired()) {
		Plugins::SqueezeCloud::Oauth2::getAccessTokenWithRefreshToken(\&_getTracks, @_);
		return;
	}

	$log->info("SoundCloud API call to ".$queryUrl);

	Slim::Networking::SimpleAsyncHTTP->new(
		# Called when a response has been received for the request.
		sub {
			my $http = shift;
			my $json = eval { decode_json($http->content) };
			my $next_href = $json->{'next_href'} || '';
			my $returnedMenu = [];

			$returnedMenu = $parser->($client, $json);

			for my $entry (@$returnedMenu) {
				push @$menu, $entry;
			};

			my $total = scalar @$menu;

			# Queries that uses recursion need to be terminated, either when the end of the list is reached (for some known search type),
			# or when the maximum is reached (for search types that are 'infinite' (e.g. search or feed))
			my $recursiveSearchTypes = ['favorites','friend','friends','liked_playlists','playlists','playlisttracks','tracks','related'];
			my $is_recursive = grep { $_ eq $searchType } @$recursiveSearchTypes;

			if (
				($next_href eq '') ||
				($total >= $quantity && !$is_recursive)) {
				
				if ($searchType eq 'friends') {
					# Sort by Name.
					$menu = [ sort { uc($a->{name}) cmp uc($b->{name}) } @$menu ];
				}

				# if quantity is still '' (meaning all), the quantity is equal to the total item retrieved
				if ($quantity eq '') {
					$quantity = $total;
				}

				_callbackTracks($menu, $index, $quantity, $callback);

			} else {;
				_getTracks($client, $searchType, $index, $quantity, $next_href, $uid, $parser, $callback, $menu);
			}

		},
		# Called when no response was received or an error occurred.
		sub {
			$log->error("error: $_[1]");
			$callback->([ { name => $_[1], type => 'text' } ]);
		},

	)->get($queryUrl, Plugins::SqueezeCloud::Oauth2::getAuthenticationHeaders());

	$log->debug('_getTracks ended.');
}

sub _callbackTracks {
	$log->debug('_callbackTracks started.');
	my ( $menu, $index, $quantity, $callback ) = @_;

	my $total = scalar @$menu;

	$callback->({
		items  => $menu,
		offset => 0,
		total  => $total,
	});
	$log->debug('_callbackTracks ended.');
}

sub metadata_provider {
	$log->debug('metadata_provider started.');
	my ( $client, $url, $args ) = @_;

	my $urn = track_key($url);
	if ( $cache->get($urn)) {
		$log->debug('Metadata cache hit on ID: ' . $urn);
		my $params = $args->{params};
		$params->{isFromCache} = 1;
		$args->{params} = $params;
		return _makeMetadata($client, _cacheReadTrack($urn), $args);
	} else {
		$log->debug('Metadata cache miss. Fetching: ' . $urn);
		if ( !$client->master->pluginData('webapifetchingMeta') ) {
			# The fetchMetadata method will invoke an asynchronous http request. This will
			# start a timer that is linked with the method fetchMetadata. Kill any pending
			# or running request that is already active for the fetchMetadata method.
			Slim::Utils::Timers::killTimers( $client, \&fetchMetadata );

			# Start fetching new metadata in the background
			$client->master->pluginData( webapifetchingMeta => 1 );
			fetchMetadata( $client, $url );
		};
	}

	$log->debug('metadata_provider ended.');

	return { };
}

# This method is called when the user has selected the last main menu where
# an URL can be entered manually. It will assemble the given URL and fetch
# the data from the server.
sub urlHandler {
	$log->debug('urlHandler started.');
	my ($client, $callback, $args) = @_;

	my $url = $args->{'search'};

	# for some reason '.'' is converted to ' ' ??? Undo this
	$url =~ s/ /./;
	# Remove mobile website prefix
	$url =~ s/\/\/m./\/\//;

	$url = URI::Escape::uri_escape_utf8($url);
	my $queryUrl = "https://api.soundcloud.com/resolve?url=$url";
	$log->info("SoundCloud API call to ".$queryUrl);

	if (Plugins::SqueezeCloud::Oauth2::isAccessTokenExpired()) {
		Plugins::SqueezeCloud::Oauth2::getAccessTokenWithRefreshToken(\&urlHandler, @_);
		return;
	}

	my $fetch = sub {
		Slim::Networking::SimpleAsyncHTTP->new(
			sub {
				my $http = shift;
				my $json = eval { decode_json($http->content) };

				if (exists $json->{'tracks'}) {
					$callback->({ items => [ _parsePlaylist($json) ] });
				} else {
					$callback->({
						items => [ _makeMetadata($client, $json) ]
					});
				}
			},
			sub {
				$log->error("error: $_[1]");
				$callback->([ { name => $_[1], type => 'text' } ]);
			},
		)->get($queryUrl, Plugins::SqueezeCloud::Oauth2::getAuthenticationHeaders());
	};

	$fetch->();

	$log->debug('urlHandler ended.');
}

# Get the tracks data from the JSON array and passes it to the parseTracks
# method which will then add a menu item for each track
sub _parsePlaylistTracks {
	$log->debug('_parsePlaylistTracks started.');
	my ($client, $json) = @_;
	my $menuEntries = [];

	$log->debug('sizesize: ' . scalar @{$json->{'tracks'}});

	for my $entry (@{$json->{'tracks'}}) {
		if ($entry->{'streamable'}) {
			push @$menuEntries, _makeMetadata($client, $entry);
		}
	}

	return $menuEntries;
	$log->debug('_parsePlaylistTracks ended.');
}

# Gets more information for the given playlist from the passed data and
# returns the menu item for it.
sub _parsePlaylist {
	$log->debug('_parsePlaylist started.');
	my ($client, $entry) = @_;
	my $menuEntry = [];

	# Add information about the track count to the playlist menu item
	my $numTracks = 0;
	my $titleInfo = "";

	# Add year
	my $year;
	if (int($entry->{'release_year'}) > 0) {
		$year = int($entry->{'release_year'});
	} elsif ($entry->{'created_at'}) {
		$year = substr $entry->{'created_at'}, 0, 4;
	}
	if ($year) {
		$titleInfo .= $year . ', ';
	}

	if (exists $entry->{'tracks'} || exists $entry->{'track_count'}) {
		$numTracks = exists $entry->{'track_count'} ? scalar($entry->{'track_count'}) : scalar(@{$entry->{'tracks'}});
		if ($numTracks eq 1) {
			$titleInfo .= "$numTracks " . lc(string('PLUGIN_SQUEEZECLOUD_TRACK'));
		} else {
			$titleInfo .= "$numTracks " . lc(string('PLUGIN_SQUEEZECLOUD_TRACKS'));
		}
	}

	# Add information about the playlist play time
	my $totalSeconds =  Slim::Utils::DateTime::timeFormat($entry->{'duration'} / 1000);
	if ($totalSeconds ne '0:00:00') {
		$titleInfo .= ', ' . $totalSeconds;
	}

	# Get the icon from the artwork_url. If no url is defined, set the default icon.
	# Shared playlists have a null artwork_url which SoundCloud might fix at some future date.
	my $icon = "";
	if (defined $entry->{'artwork_url'}) {
		$icon = $entry->{'artwork_url'};
		$icon =~ s/-large/-t500x500/g;
	}

	# Get the title and add the additional information to it
	my $title = $entry->{'title'};
	if ($titleInfo) {
		$title .= " ($titleInfo)";
	}

	# Create the menu array
	$menuEntry = {
		name => $title,
		type => 'playlist',
		icon => $icon,
		url => \&tracksHandler,
		passthrough => [ { type => (exists $entry->{'tracks_uri'} ? 'playlisttracks' : 'playlists'), pid => $entry->{'urn'}, parser => (exists $entry->{'tracks_uri'} ? \&_parseTracks : \&_parsePlaylistTracks) }],
	};

	$log->debug('_parsePlaylist ended.');

	return $menuEntry;
}

# Parses the available playlists from the JSON array and gets the information
# for each playlist. Each playlist will be added as a separate menu entry.
sub _parsePlaylists {
	$log->debug('_parsePlaylists started.');
	my ($client, $json) = @_;
	my $menuEntries = [];

	for my $entry (@{$json->{'collection'}}) {
		push @$menuEntries, _parsePlaylist($client, $entry);
	};

	return $menuEntries;
	$log->debug('_parsePlaylists ended.');
}

# Shows the three available menu entries favorites, tracks and playlists
# with the received count information for a selected friend.
sub _parseFriend {
	$log->debug('_parseFriend started.');
	my ($client, $entry) = @_;
	my $menuEntries = [];

	my $image = $entry->{'avatar_url'};
	my $name = $entry->{'username'} || $entry->{'full_name'};
	my $favorite_count = $entry->{'public_favorites_count'};
	my $track_count = $entry->{'track_count'};
	my $playlist_count = $entry->{'playlist_count'};
	my $urn = $entry->{'urn'};

	if ($favorite_count > 0) {
		push @$menuEntries, {
			name => string('PLUGIN_SQUEEZECLOUD_FAVORITES'),
			type => 'playlist',
			url => \&tracksHandler,
			passthrough => [ { type => 'favorites', uid => $urn, max => $favorite_count }],
		};
	}

	if ($track_count > 0) {
		push @$menuEntries, {
			name => string('PLUGIN_SQUEEZECLOUD_TRACKS'),
			type => 'playlist',
			url => \&tracksHandler,
			passthrough => [ { type => 'tracks', uid => $urn, max => $track_count }],
		};
	}

	if ($playlist_count > 0) {
		push @$menuEntries, {
			name => string('PLUGIN_SQUEEZECLOUD_PLAYLISTS'),
			type => 'link',
			url => \&tracksHandler,
			passthrough => [ { type => 'playlists', uid => $urn, max => $playlist_count,
			parser => \&_parsePlaylists } ]
		};
	}

	$log->debug('_parseFriend ended.');

	return $menuEntries;
}

# Goes through the list of available friends from the JSON data and parses the
# information for each friend (which is defined in the parseFriend method).
# Each friend is added as a separate menu entry.
sub _parseFriends {
	$log->debug('_parseFriends started.');
	my ($client, $json) = @_;
	my $menuEntries = [];

	for my $entry (@{$json->{'collection'}}) {
		my $image = $entry->{'avatar_url'};
		my $name = $entry->{'username'} || $entry->{'full_name'};
		my $urn = $entry->{'urn'};

		# Add the menu entry with the information for one friend.
		push @$menuEntries, {
			name => $name,
			icon => $image,
			image => $image,
			type => 'link',
			url => \&tracksHandler,
			passthrough => [ { type => 'friend', uid => $urn, parser => \&_parseFriend} ]
		};
	}

	return $menuEntries;

	$log->debug('_parseFriends ended.');
}

# Parses the given data. If the data is a playlist the number of tracks and
# some additional data will be retrieved. The playlist or if the data is a
# track will then be shown as a menu item.
sub _parseActivity {
	$log->debug('_parseActivity started.');
	my ($client, $entry) = @_;

	my $created_at = $entry->{'created_at'};
	my $origin = $entry->{'origin'};
	my $type = $entry->{'type'};

	# If the API returned who reposted then we could add it to the trackentry here.
	# if ($type =~ /track\:repost.*/) {	
	# }

	# The .* after playlist in the regex is needed to catch reposts.
	if ($type =~ /playlist.*/) {

		my $playlistItem = _parsePlaylist($client, $origin);

		$log->debug('_parseActivity ended.');
		return $playlistItem;
	} else {
		my $track = $origin->{'track'} || $origin;

		my $trackentry = _makeMetadata($client, $track);

		$log->debug('_parseActivity ended.');
		return $trackentry;
	}

}

# Parses all available items in the collection.
# Each item can either be a playlist or a track.
sub _parseActivities {
	$log->debug('_parseActivities started.');
	my ($client, $json) = @_;
	my $menuEntries = [];

	my $collection = $json->{'collection'};

	for my $entry (@$collection) {
		push @$menuEntries, _parseActivity($client, $entry);
	}

	return $menuEntries;

	$log->debug('_parseActivities ended.');
}

sub track_key {
	my $url = shift;

	if ($url =~ /soundcloud\:\/\/(.*)/i) {
		return $1;
	}
	return '';
}

sub playerMenu { shift->can('nonSNApps') ? undef : 'RADIO' }

# First method that is called after the plugin has been initialized.
# Creates the top level menu items that the plugin provides.
sub toplevel {
	$log->debug('toplevel started.');
	my ($client, $callback, $args) = @_;

	# These are the available main menus. The variable type defines the menu
	# type (search allows text input, link opens another menu), the url defines
	# the method that shall be called when the user has selected the menu entry.
	# The array passthrough holds additional parameters that is passed to the
	# method defined by the url variable.
	my $callbacks = [];

	# Add the following menu items only when the user is logged in
	if (Plugins::SqueezeCloud::Oauth2::isLoggedIn()) {

		# Menu entry to show all activities (Stream)
		push(@$callbacks,
			{ name => string('PLUGIN_SQUEEZECLOUD_ACTIVITIES'), type => 'link',
				url  => \&tracksHandler, passthrough => [ { type => 'activities', parser => \&_parseActivities} ] }
		);

		# Menu entry to show the 'friends' the user is following
		push(@$callbacks,
			{ name => string('PLUGIN_SQUEEZECLOUD_FRIENDS'), type => 'link',
				url  => \&tracksHandler, passthrough => [ { type => 'friends', parser => \&_parseFriends} ] },
		);

		# Menu entry to show the 'my playlists' the user is following
		push(@$callbacks,
			{ name => string('PLUGIN_SQUEEZECLOUD_MY_PLAYLISTS'), type => 'link',
				url  => \&tracksHandler, passthrough => [ { type => 'playlists', parser => \&_parsePlaylists} ] },
		);

		# Menu entry to show the 'liked playlists' the user is following
		push(@$callbacks,
			{ name => string('PLUGIN_SQUEEZECLOUD_LIKED_PLAYLISTS'), type => 'link',
				url  => \&tracksHandler, passthrough => [ { type => 'liked_playlists', parser => \&_parsePlaylists} ] },
		);

		# Menu entry to show the users favorites
		push(@$callbacks,
			{ name => string('PLUGIN_SQUEEZECLOUD_LIKED_TRACKS'), type => 'link',
				url  => \&tracksHandler, passthrough => [ { type => 'favorites' } ] }
		);

		# Show a quick-entry menu for tags (genres)
		# The SoundCloud API does not provide a way to get popular tags. This is the list of genres (tags) that can be
		# choosen when uploading a new track.
		my $tags = [
			"Alternative Rock",
			"Ambient",
			"Classical",
			"Country",
			"Dance & EDM",
			"Dancehall",
			"Deep House",
			"Disco",
			"Drum & Bass",
			"Dubstep",
			"Electronic",
			"Folk & Singer-Songwriter",
			"Hip-Hop & Rap",
			"House",
			"Indie",
			"Jazz & Blues",
			"Latin",
			"Metal",
			"Piano",
			"Pop",
			"R&B & Soul",
			"Reggae",
			"Reggaeton",
			"Rock",
			"Soundtrack",
			"Speech",
			"Techno",
			"Trance",
			"Trap",
			"Triphop",
		];
		push(@$callbacks,
			{ 
				name => string('PLUGIN_SQUEEZECLOUD_GENRES'), 
				items => [ map {
					{ name => $_, type => 'link',
					  url  => \&tracksHandler, passthrough => [ { type => 'tags', params => '&order=hotness', search => $_ } ]
					}
				} @$tags ]
			}
		);


		# Menu entry 'New tracks'
		push(@$callbacks,
		{ name => string('PLUGIN_SQUEEZECLOUD_NEW') , type => 'link',
			url  => \&tracksHandler, passthrough => [ { params => '&order=created_at' } ], }
		);

		# Menu entry 'Hot tracks'
		# An approximation of the 'New & hot: All music genres' set list.
		my $from = (strftime "%Y-%m-%d %H:%M:%S", (localtime(time() - (7 * 24 * 60 * 60))));
		my $to = strftime "%Y-%m-%d %H:%M:%S", localtime;
		my $param = '&' . URI::Escape::uri_escape_utf8('created_at[from]') . '=' . URI::Escape::uri_escape_utf8($from) .
					'&' . URI::Escape::uri_escape_utf8('created_at[to]') . '=' . URI::Escape::uri_escape_utf8($to);
		push(@$callbacks,
		{ name => string('PLUGIN_SQUEEZECLOUD_HOT') . ' ' . string('PLUGIN_SQUEEZECLOUD_TRACKS'), type => 'link',
			url  => \&tracksHandler, passthrough => [ { params => $param . '&order=hotness' } ], }
		);

		# Menu entry 'Search'
		push(@$callbacks,
			{
				name => string('PLUGIN_SQUEEZECLOUD_SEARCH'),
				items => [
					# Menu entry 'Search'
					{ name => string('PLUGIN_SQUEEZECLOUD_SEARCH'), type => 'search',
						url  => \&tracksHandler, passthrough => [ { params => '&order=hotness' } ]
					},
					# Menu entry 'Search Artists'
					{ name => string('PLUGIN_SQUEEZECLOUD_FRIENDS_SEARCH'), type => 'search',
						url  => \&tracksHandler, passthrough => [ { type => 'users', parser => \&_parseFriends, params => '&order=hotness' } ]
					},
					# Menu entry 'Tags'
					{ name => string('PLUGIN_SQUEEZECLOUD_TAGS'), type => 'search',
						url  => \&tracksHandler, passthrough => [ { type => 'tags', params => '&order=hotness' } ]
					},
					# Menu entry 'Playlists'
					{ name => string('PLUGIN_SQUEEZECLOUD_PLAYLIST_SEARCH'), type => 'search',
						url  => \&tracksHandler, passthrough => [ { type => 'playlistsearch', parser => \&_parsePlaylists, params => '&order=hotness' } ]
					}
				]
			}
		);

		# Menu entry to enter an URL manually
		push(@$callbacks,
			{ name => string('PLUGIN_SQUEEZECLOUD_URL'), type => 'search', url  => \&urlHandler, }
		);

	} else {
		push(@$callbacks,
			{ name => string('PLUGIN_SQUEEZECLOUD_LOGIN'), type => 'text' }
		);
	}

	$log->debug('toplevel ended.');

	# Add the menu entries from the menu array. It is responsible for calling
	# the correct method (url) and passing any parameters.
	$callback->($callbacks);
}

# Always end with a 1 to make Perl happy
1;
