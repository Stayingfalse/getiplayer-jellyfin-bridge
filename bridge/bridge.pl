#!/usr/bin/env perl
# JSON API in front of get_iplayer. Runs inside the get_iplayer container and
# drives it only through its command line and its own profile files.
use Mojolicious::Lite -signatures;

use Digest::MD5 qw(md5_hex);
use Encode      qw(decode encode);
use Fcntl       qw(O_WRONLY O_CREAT O_EXCL);
use Mojo::File  qw(path);
use Mojo::JSON  qw(decode_json encode_json true false);
use Mojo::Promise;
use Mojo::Util  qw(secure_compare);
use POSIX       ();

my $VERSION = '0.2.0';

my $PROFILE    = path($ENV{GETIPLAYER_PROFILE}   || '/config/.get_iplayer');
my $STATE_DIR  = path($ENV{BRIDGE_STATE_DIR}     || '/config/jellyfin-bridge');
my $DOWNLOADS  = ($ENV{BRIDGE_DOWNLOADS}         || '/downloads') =~ s{/+$}{}r;
my $GETIPLAYER = $ENV{BRIDGE_GETIPLAYER}         || '/app/get_iplayer/get_iplayer';
my $FILMS      = 'Films';    # The plugin looks for this folder by name.
my $PROGRAMMES = $ENV{BRIDGE_PROGRAMMES_URL}     || 'https://www.bbc.co.uk/programmes';
my $SETTLE     = $ENV{BRIDGE_SETTLE_SECONDS}     || 300;
my $TICK       = $ENV{BRIDGE_TICK_SECONDS}       || 10;

# The same "Series 3" suffix get_iplayer strips to make <nameshort>.
my $SERIES = qr/:?\s*(?:Series|Cyfres|Season)\s+\d.*$/i;

$STATE_DIR->make_path({mode => 0700});
my $STATE_FILE = $STATE_DIR->child('state.json');
my $RUN_LOG    = $STATE_DIR->child('last-run.log');

app->secrets([md5_hex(rand . $$ . time)]);    # sessions are not used
app->log->level($ENV{BRIDGE_LOG_LEVEL} || 'info');

# --- API key -----------------------------------------------------------------

sub load_api_key {
  if (length(my $key = $ENV{BRIDGE_API_KEY} // '')) {
    die "BRIDGE_API_KEY must be at least 16 characters\n" if length $key < 16;
    return $key;
  }
  my $file = $STATE_DIR->child('api_key');
  if (!-s $file) {
    open my $random, '<:raw', '/dev/urandom' or die "Cannot read /dev/urandom: $!\n";
    read($random, my $bytes, 32) == 32 or die "Short read from /dev/urandom\n";
    unlink $file;
    sysopen my $fh, $file, O_WRONLY | O_CREAT | O_EXCL, 0600 or die "Cannot write $file: $!\n";
    print $fh unpack('H*', $bytes);
    close $fh or die "Cannot write $file: $!\n";
    app->log->info("Generated an API key in $file");
  }
  return $file->slurp =~ s/\s+//gr;
}
my $API_KEY = load_api_key();

# --- Bridge state: who asked for what ----------------------------------------
# get_iplayer's own queue and history stay the source of truth for progress.

my $state = -s $STATE_FILE ? decode_json($STATE_FILE->slurp) : {};
$state->{requests} //= {};
$state->{follows}  //= {};

sub save_state {
  my $tmp = $STATE_DIR->child('state.json.tmp');
  $tmp->spew(encode_json($state));
  rename $tmp, $STATE_FILE or die "Cannot replace $STATE_FILE: $!\n";
}

# --- get_iplayer's files -----------------------------------------------------

# Re-parse a file only when it changes.
my %parsed;

sub parse_cached ($file, $parser) {
  my @stat = stat $file or return $parser->('');
  my $stamp = join ':', @stat[1, 7, 9];
  my $entry = $parsed{$file};
  return $entry->{data} if $entry && $entry->{stamp} eq $stamp;
  $entry = $parsed{$file} = {stamp => $stamp, data => $parser->(decode('UTF-8', path($file)->slurp))};
  return $entry->{data};
}

sub show_name ($name) {
  my $show = $name =~ s/$SERIES//r;
  return length $show ? $show : $name;
}

sub parse_index ($text) {
  my (@fields, %by_pid);
  for my $line (split /\n/, $text) {
    if ($line =~ /^#(.+\|.+)/) { @fields = split /\|/, $1; next }
    next if !@fields || $line =~ /^[#\s]/;
    my %prog;
    @prog{@fields} = split /\|/, $line, -1;
    next unless $prog{pid};
    $prog{show} = show_name($prog{name} // '');
    $by_pid{$prog{pid}} = \%prog;
  }
  return \%by_pid;
}

sub index_for ($type) { parse_cached($PROFILE->child("$type.cache"), \&parse_index) }

sub find_programme ($pid) { index_for('tv')->{$pid} || index_for('radio')->{$pid} }

my @HISTORY = qw(pid name episode type timeadded mode filename versions duration desc
  channel categories thumbnail guidance web episodenum seriesnum);

sub history {
  return parse_cached($PROFILE->child('download_history'), sub ($text) {
    my %by_pid;
    for my $line (split /\n/, $text) {
      next if $line =~ /^[#\s]/;
      my %entry;
      @entry{@HISTORY} = split /\|/, $line, -1;
      $by_pid{$entry{pid}} = \%entry if $entry{pid};    # later lines win
    }
    return \%by_pid;
  });
}

sub queue_file ($pid) { $PROFILE->child('pvr', "ONCE_$pid") }

# get_iplayer allows one PVR run at a time and records its process ID here.
sub pvr_running {
  my $lock = $PROFILE->child('pvr_lock');
  return 0 unless -s $lock;
  my ($owner) = (eval { $lock->slurp } // '') =~ /^(\d+)/ or return 0;
  return kill(0, $owner) ? 1 : 0;
}

# --- Running get_iplayer -----------------------------------------------------

# A child process inherits every open connection. Left alone, clients would not see the
# bridge close theirs until the download ended, and would wait on dead connections.
sub drop_connections {
  POSIX::close(path($_)->basename) for grep { (readlink // '') =~ /^socket:/ } glob '/proc/self/fd/*';
}

# Quick commands. Resolves to combined output; exit codes are not dependable.
sub cli_p (@args) {
  return Mojo::IOLoop->subprocess->run_p(sub {
    drop_connections();
    open STDERR, '>&', \*STDOUT;
    open my $out, '-|', $GETIPLAYER, @args or die "Cannot run get_iplayer: $!\n";
    local $/;
    my $text = <$out>;
    close $out;
    return $text // '';
  });
}

my $active;    # PID being downloaded by the bridge

# --- Films -------------------------------------------------------------------
# Films get a folder of their own, because Jellyfin needs a separate library for them.

# Made in advance, and not left empty: Jellyfin can only add folders that exist, and skips
# empty ones. The fixed date keeps anything that copies the downloads from copying it again.
sub make_films_folder {
  return unless -d $DOWNLOADS;
  my $about = path($DOWNLOADS, $FILMS)->make_path->child('about-this-folder.txt');
  return if -e $about;
  $about->spew("Films from iPlayer are saved here. This file keeps the folder from being empty.\n");
  utime 1_700_000_000, 1_700_000_000, $about;
}
eval { make_films_folder(); 1 } or app->log->error("Could not make the films folder: $@");

app->ua->connect_timeout(5)->request_timeout(10)->max_redirects(3);

# The index doesn't say what is a film, but the BBC's programme page does.
sub is_film_p ($prog) {
  return Mojo::Promise->resolve(0) if $prog->{type} ne 'tv';
  return app->ua->get_p("$PROGRAMMES/$prog->{pid}.json")->then(sub ($tx) {
    my $programme = ($tx->result->is_success && $tx->res->json('/programme')) || die 'HTTP ' . $tx->res->code . "\n";
    return scalar grep { ($_->{key} // '') eq 'films' } @{$programme->{categories} // []};
  })->catch(sub ($err) {
    app->log->error("Could not check whether $prog->{pid} is a film: $err");
    return 0;
  });
}

# get_iplayer keeps these with the queued download, so its hourly retries use them too.
sub film_options {
  my $title = '<nameshort>< - episodeshort>';
  return ('--output-tv', "$DOWNLOADS/$FILMS", '--subdir', '--subdir-format', $title,
    '--file-prefix', "$title <pid>", '--whitespace');
}

# Films that came another way, such as get_iplayer's own web page, are moved afterwards.
# Not straight away, because get_iplayer adds tags and subtitles after recording a download
# as finished. Not after most of a day either, when something may be archiving them.
sub move_films {
  return if $active || pvr_running();
  for my $entry (values %{history()}) {
    next unless ($entry->{type} // '') eq 'tv' && ($entry->{categories} // '') =~ /(?:^|,)Films(?:,|$)/;
    my $age = time - ($entry->{timeadded} || 0);
    next if $age < $SETTLE || $age > 20 * 3600 || $state->{moved}{$entry->{pid}};
    my $from = path(encode('UTF-8', $entry->{filename} // ''));
    next if $from !~ m{^\Q$DOWNLOADS\E/(?!\Q$FILMS\E/)} || !-f $from;

    my $title = join ' - ', grep { length && $_ ne '-' } map { $_ // '' } @$entry{qw(name episode)};
    $title = substr($title =~ s{[\s/\\:*?"<>|\x00-\x1f]+}{ }gr =~ s/^[\s.]+|[\s.]+$//gr, 0, 80) || $entry->{pid};
    my ($stem, $ext) = $from->basename =~ /^(.*)(\.[^.]+)$/ or next;
    my $to = path($DOWNLOADS, $FILMS, encode('UTF-8', $title))->make_path;
    my $name = encode('UTF-8', "$title $entry->{pid}");
    next if -e $to->child("$name$ext");
    rename $from, $to->child("$name$ext") or die "Cannot move $from: $!\n";
    rename $from->sibling("$stem.srt"), $to->child("$name.srt") if -e $from->sibling("$stem.srt");
    rmdir $from->dirname;    # Only if nothing else is in it.
    $state->{moved}{$entry->{pid}} = "$FILMS/$title/$title $entry->{pid}$ext";
    save_state();
    app->log->info("Moved $entry->{pid} to the films folder");
  }
}

sub failure_reason ($log) {
  return 'The BBC refused the download because this server does not appear to be in the UK'
    if $log =~ /outside the UK/;
  my @lines = grep { !/Failed to download URL|Response:|Ignore this warning|TV licence|PVR Run:/ }
    $log =~ /^(?:WARNING|ERROR): (.+)$/mg;
  return @lines ? substr($lines[-1], 0, 300) : 'get_iplayer could not download this programme';
}

# New requests start straight away instead of waiting for the hourly PVR run.
# A failed one is left queued, so the hourly run retries it.
sub start_next {
  return if $active || pvr_running();
  my $requests = $state->{requests};
  my ($pid) = sort { $requests->{$a}{requested_at} <=> $requests->{$b}{requested_at} || $a cmp $b }
    grep { !$requests->{$_}{attempted_at} && -e queue_file($_) } keys %$requests;
  return unless $pid;

  $active = $pid;
  $requests->{$pid}{attempted_at} = time;
  save_state();
  app->log->info("Downloading $pid");

  Mojo::IOLoop->subprocess->run_p(sub {
    drop_connections();
    open STDOUT, '>', $RUN_LOG or die "Cannot write $RUN_LOG: $!\n";
    open STDERR, '>&', \*STDOUT;
    system {$GETIPLAYER} $GETIPLAYER, '--pvr-single', "ONCE_$pid";
    return $?;
  })->then(sub ($status) {
    my $request = $requests->{$pid} or return;
    return if history()->{$pid};
    my $log = decode('UTF-8', $RUN_LOG->slurp);
    if ($log =~ /PVR is already running/) { delete $request->{attempted_at} }
    else                                  { $request->{error} = failure_reason($log) }
  })->catch(sub ($err) {
    $requests->{$pid}{error} = 'The bridge could not run get_iplayer' if $requests->{$pid};
    app->log->error("Running get_iplayer for $pid failed: $err");
  })->finally(sub {
    $active = undef;
    save_state();
    app->log->info("Finished $pid: " . status_of($pid));
  })->catch(sub ($err) { app->log->error($err) });
}

# --- JSON views --------------------------------------------------------------

sub number ($value) { defined $value && $value =~ /^\d+$/ ? $value + 0 : undef }
sub text   ($value) { length($value // '') ? $value : undef }

# undef means get_iplayer knows nothing about it.
sub status_of ($pid) {
  return 'completed'   if history()->{$pid};
  return 'downloading' if defined $active && $active eq $pid;
  return undef unless -e queue_file($pid);
  return $state->{requests}{$pid} && $state->{requests}{$pid}{error} ? 'failed' : 'queued';
}

sub programme_view ($prog) {
  return {
    pid         => $prog->{pid},
    type        => $prog->{type},
    show        => $prog->{show},
    name        => $prog->{name},
    episode     => text($prog->{episode}),
    season      => number($prog->{seriesnum}),
    number      => number($prog->{episodenum}),
    channel     => text($prog->{channel}),
    available   => text($prog->{available}),
    expires_at  => number($prog->{expires}),
    seconds     => number($prog->{duration}),
    description => text($prog->{desc}),
    web         => text($prog->{web}),
    thumbnail   => text($prog->{thumbnail}),
    status      => status_of($prog->{pid}),
  };
}

sub history_view ($entry) {
  my $file = $entry->{filename} // '';
  my $moved = $state->{moved}{$entry->{pid}};
  return {
    pid          => $entry->{pid},
    type         => $entry->{type},
    show         => show_name($entry->{name} // ''),
    name         => $entry->{name},
    episode      => text($entry->{episode}),
    season       => number($entry->{seriesnum}),
    number       => number($entry->{episodenum}),
    channel      => text($entry->{channel}),
    description  => text($entry->{desc}),
    web          => text($entry->{web}),
    thumbnail    => text($entry->{thumbnail}),
    completed_at => number($entry->{timeadded}),
    # Relative, because Jellyfin sees the same tree under another path.
    path => $moved // ($file =~ s{^\Q$DOWNLOADS\E/+}{} ? $file : undef),
  };
}

sub request_view ($pid) {
  my $request = $state->{requests}{$pid};
  my $status  = status_of($pid) // 'removed';
  my $done    = history()->{$pid};
  return {
    pid          => $pid,
    status       => $status,
    error        => $status eq 'failed' ? $request->{error} : undef,
    requested_at => $request->{requested_at},
    users        => [map { {id => $_, name => $request->{users}{$_}} } sort keys %{$request->{users}}],
    (map { $_ => $request->{$_} } qw(type show name episode)),
    completed_at => $done ? number($done->{timeadded})  : undef,
    path         => $done ? history_view($done)->{path} : undef,
  };
}

sub follow_view ($id) {
  my $follow = $state->{follows}{$id};
  return {
    id    => $id,
    type  => $follow->{type},
    show  => $follow->{show},
    users => [map { {id => $_, name => $follow->{users}{$_}} } sort keys %{$follow->{users}}],
  };
}

# --- Request helpers ---------------------------------------------------------

helper fail => sub ($c, $code, $message) {
  $c->render(json => {error => $message}, status => $code);
  return;    # empty in list context, so callers can use "or return"
};

# {pid, user: {id, name}} naming a programme in the index, or an error response.
helper programme_request => sub ($c) {
  my $body = $c->req->json;
  return $c->fail(400, 'Expected a JSON object') unless ref $body eq 'HASH';
  my $user = $body->{user};
  return $c->fail(400, 'user.id is required')
    unless ref $user eq 'HASH' && !ref $user->{id} && ($user->{id} // '') =~ /\A[\w-]{1,64}\z/a;
  my $name = ref $user->{name} ? '' : substr($user->{name} // '', 0, 100);
  my $pid  = $body->{pid};
  return $c->fail(400, 'pid is not valid') if ref $pid || ($pid // '') !~ /\A[a-z0-9]{8,15}\z/;
  my $prog = find_programme($pid) or return $c->fail(404, 'That programme is not in the index');
  return ($prog, $user->{id}, $name);
};

helper paged => sub ($c, $key, $items, $view) {
  my $limit  = number($c->param('limit'))  // 50;
  my $offset = number($c->param('offset')) // 0;
  $limit = 500 if $limit > 500;
  my $last = $offset + $limit > @$items ? $#$items : $offset + $limit - 1;
  my @page = @$items[$offset .. $last];
  $c->render(json => {total => scalar @$items, offset => $offset, $key => [map { $view->($_) } @page]});
};

helper matching_programmes => sub ($c) {
  my $type = $c->param('type') // 'tv';
  return $c->fail(400, 'type must be tv or radio') unless $type =~ /\A(?:tv|radio)\z/;
  my @words = split ' ', lc($c->param('q') // '');
  my ($channel, $show) = map { $c->param($_) } qw(channel show);
  return [
    grep {
      my $prog     = $_;
      my $haystack = lc join ' ', map { $prog->{$_} // '' } qw(name episode desc);
      (!length($channel // '') || ($prog->{channel} // '') eq $channel)
        && (!length($show // '') || $prog->{show} eq $show)
        && !grep { index($haystack, $_) < 0 } @words
    } values %{index_for($type)}
  ];
};

# --- Routes ------------------------------------------------------------------

get '/api/v1/health' => {json => {ok => true, version => $VERSION}};

my $api = app->routes->under('/api/v1' => sub ($c) {
  return 1 if secure_compare(encode('UTF-8', $c->req->headers->header('X-Api-Key') // ''), $API_KEY);
  $c->fail(401, 'Missing or wrong X-Api-Key');
  return undef;
});

$api->get('/status' => sub ($c) {
  my %index;
  for my $type (qw(tv radio)) {
    my $file = $PROFILE->child("$type.cache");
    $index{$type} = {programmes => scalar keys %{index_for($type)}, updated_at => (stat $file)[9]} if -e $file;
  }
  $c->render(json => {
    version     => $VERSION,
    index       => \%index,
    downloading => $active,
    pvr_running => pvr_running() ? true : false,
  });
});

$api->get('/programmes' => sub ($c) {
  my $found = $c->matching_programmes or return;
  my @sorted = sort { ($b->{available} // '') cmp ($a->{available} // '') || $a->{pid} cmp $b->{pid} } @$found;
  $c->paged(programmes => \@sorted, \&programme_view);
});

$api->get('/programmes/:pid' => sub ($c) {
  my $prog = find_programme($c->param('pid')) or return $c->fail(404, 'That programme is not in the index');
  $c->render(json => programme_view($prog));
});

$api->get('/shows' => sub ($c) {
  my $found = $c->matching_programmes or return;
  my %shows;
  for my $prog (@$found) {
    my $show = $shows{$prog->{show}} //= {show => $prog->{show}, episodes => 0, latest => ''};
    $show->{episodes}++;
    next if ($prog->{available} // '') lt $show->{latest};
    $show->{latest} = $prog->{available} // '';
    @$show{qw(channel thumbnail)} = map { text($prog->{$_}) } qw(channel thumbnail);
  }
  $c->paged(shows => [sort { lc $a->{show} cmp lc $b->{show} } values %shows], sub ($show) {$show});
});

$api->get('/channels' => sub ($c) {
  my $found = $c->matching_programmes or return;
  my %count;
  $count{$_->{channel}}++ for grep { length($_->{channel} // '') } @$found;
  $c->render(json => {channels => [map { {channel => $_, programmes => $count{$_}} } sort keys %count]});
});

$api->get('/history' => sub ($c) {
  my $since = number($c->param('since')) // 0;
  my @done  = sort { $b->{timeadded} <=> $a->{timeadded} || $a->{pid} cmp $b->{pid} }
    grep { ($_->{timeadded} || 0) >= $since } values %{history()};
  $c->paged(history => \@done, \&history_view);
});

$api->get('/requests' => sub ($c) {
  my $requests = $state->{requests};
  my $user     = $c->param('user');
  my @pids     = sort { $requests->{$b}{requested_at} <=> $requests->{$a}{requested_at} || $a cmp $b }
    grep { !defined $user || exists $requests->{$_}{users}{$user} } keys %$requests;
  $c->paged(requests => \@pids, \&request_view);
});

$api->get('/requests/:pid' => sub ($c) {
  my $pid = $c->param('pid');
  return $c->fail(404, 'No such request') unless $state->{requests}{$pid};
  $c->render(json => request_view($pid));
});

# Asking again for a failed programme retries it.
$api->post('/requests' => sub ($c) {
  my ($prog, $user, $name) = $c->programme_request or return;
  my $pid    = $prog->{pid};
  my $status = status_of($pid) // '';

  my $record = sub {
    my $request = $state->{requests}{$pid} //= {requested_at => time, map { $_ => $prog->{$_} } qw(type show name episode)};
    $request->{users}{$user} = $name;
    delete @$request{qw(attempted_at error)} unless $status eq 'downloading';
    save_state();
    $c->render(json => request_view($pid), status => $status eq 'completed' ? 200 : 202);
    Mojo::IOLoop->next_tick(sub { start_next() });
  };
  return $record->() if $status;

  $c->render_later;
  is_film_p($prog)->then(sub ($film) {
    return cli_p('--pvr-queue', '--pid', $pid, '--type', $prog->{type}, $film ? film_options() : ());
  })->then(sub ($output) {
    return $record->() if -e queue_file($pid);
    app->log->error("get_iplayer did not queue $pid: $output");
    $c->fail(502, 'get_iplayer did not accept the request');
  })->catch(sub ($err) {
    app->log->error("Queueing $pid failed: $err");
    $c->fail(500, 'The request could not be queued');
  });
});

# Withdraws one user. The download is cancelled once nobody wants it.
$api->delete('/requests/:pid' => sub ($c) {
  my $pid     = $c->param('pid');
  my $user    = $c->param('user') // return $c->fail(400, 'user is required');
  my $request = $state->{requests}{$pid};
  return $c->fail(404, 'No such request') unless $request && exists $request->{users}{$user};

  my $last = keys %{$request->{users}} == 1;
  return $c->fail(409, 'It is already downloading') if $last && (status_of($pid) // '') eq 'downloading';

  delete $request->{users}{$user};
  if ($last) {
    delete $state->{requests}{$pid};
    unlink queue_file($pid);
  }
  save_state();
  $c->rendered(204);
});

$api->get('/follows' => sub ($c) {
  my $follows = $state->{follows};
  my $user    = $c->param('user');
  my @ids     = sort { lc $follows->{$a}{show} cmp lc $follows->{$b}{show} || $a cmp $b }
    grep { !defined $user || exists $follows->{$_}{users}{$user} } keys %$follows;
  $c->paged(follows => \@ids, \&follow_view);
});

sub follow_file ($id) { $PROFILE->child('pvr', $id) }

# Follow the show a programme belongs to. The hourly PVR run does the downloads.
$api->post('/follows' => sub ($c) {
  my ($prog, $user, $name) = $c->programme_request or return;
  my ($show, $type) = @$prog{qw(show type)};
  my $key = encode('UTF-8', "$type|" . lc $show);
  my $id  = 'JF_' . substr($show =~ s/[^A-Za-z0-9]+/_/gr, 0, 40) . '_' . substr(md5_hex($key), 0, 8);

  my $record = sub {
    my $follow = $state->{follows}{$id} //= {show => $show, type => $type};
    $follow->{users}{$user} = $name;
    save_state();
    $c->render(json => follow_view($id), status => 201);
  };
  return $record->() if -e follow_file($id);

  # Wildcards for anything but plain characters avoid quoting and encoding traps.
  my $pattern = $show =~ s/([^A-Za-z0-9 ])/ord $1 < 128 ? '.' : '.{1,4}'/ger;
  $c->render_later;
  cli_p('--pvr-add', $id, '--type', $type, "^$pattern(:? *(Series|Cyfres|Season) +[0-9].*)?\$")->then(sub ($output) {
    return $record->() if -e follow_file($id);
    app->log->error("get_iplayer did not save $id: $output");
    $c->fail(502, 'get_iplayer did not accept the follow');
  })->catch(sub ($err) {
    app->log->error("Following $show failed: $err");
    $c->fail(500, 'The show could not be followed');
  });
});

$api->delete('/follows/:id' => sub ($c) {
  my $id     = $c->param('id');
  my $user   = $c->param('user') // return $c->fail(400, 'user is required');
  my $follow = $state->{follows}{$id};
  return $c->fail(404, 'No such follow') unless $follow && exists $follow->{users}{$user};

  delete $follow->{users}{$user};
  if (!%{$follow->{users}}) {
    delete $state->{follows}{$id};
    unlink follow_file($id);
  }
  save_state();
  $c->rendered(204);
});

any '/*whatever' => {whatever => ''} => sub ($c) { $c->fail(404, 'Not found') };

Mojo::IOLoop->recurring($TICK => sub {
  start_next();
  eval { move_films(); 1 } or app->log->error("Could not move a film: $@");
});

app->start;
