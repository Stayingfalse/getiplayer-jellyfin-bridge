use Mojo::Base -strict, -signatures;
use utf8;

use Mojo::File qw(curfile path tempdir);
use Mojo::JSON qw(decode_json true);
use Mojo::Server::Daemon;
use Mojolicious;
use Test::Mojo;
use Test::More;

my $dir     = tempdir;
my $profile = $dir->child('profile')->make_path;
my $KEY     = 'test-key-0123456789';
my $downloads = $dir->child('downloads')->make_path;

# Stands in for the BBC's programme pages.
my $bbc = Mojolicious->new;
$bbc->log->level('fatal');
my %categories = (b0000001 => [{key => 'animation'}], b0000006 => [{key => 'animation'}, {key => 'films'}]);
$bbc->routes->get('/:pid' => [format => ['json']] => sub ($c) {
  my $found = $categories{$c->param('pid')} or return $c->render(json => {}, status => 404);
  $c->render(json => {programme => {categories => $found}});
});
my $daemon = Mojo::Server::Daemon->new(app => $bbc, listen => ['http://127.0.0.1'], silent => 1)->start;

%ENV = (
  %ENV,
  GETIPLAYER_PROFILE  => "$profile",
  BRIDGE_STATE_DIR    => $dir->child('state')->to_string,
  BRIDGE_GETIPLAYER   => curfile->sibling('bin', 'get_iplayer')->to_string,
  BRIDGE_API_KEY      => $KEY,
  BRIDGE_DOWNLOADS    => "$downloads",
  BRIDGE_PROGRAMMES_URL => 'http://127.0.0.1:' . $daemon->ports->[0],
  BRIDGE_TICK_SECONDS => 0.1,
  BRIDGE_SETTLE_SECONDS => 60,
  BRIDGE_LOG_LEVEL    => 'fatal',
  FAKE_SECONDS        => 0.3,
);

$profile->child('tv.cache')->spew(<<'CACHE', 'UTF-8');
#index|type|name|episode|seriesnum|episodenum|pid|channel|available|expires|duration|desc|web|thumbnail|timeadded
1|tv|Hey Duggee: Series 3|The Tidy Up Badge|3|4|b0000001|CBeebies|2026-12-20T10:00:00Z|1800000000|420|Duggee tidies|https://www.bbc.co.uk/programmes/b0000001|https://img/1.jpg|1|
2|tv|Hey Duggee: Series 2|The Café Badge|2|1|b0000002|CBeebies|2026-12-21T10:00:00Z|1800000000|420|Coffee|||1|
3|tv|Panorama|A Report|||b0000003|BBC One|2026-12-22T10:00:00Z|1800000000|1800|News|||1|
4|tv|Beyoncé (Live)|At Home|||b0000004|BBC One|2026-12-19T10:00:00Z|1800000000|1800|Music|||1|
5|tv|Newsnight|Monday|||b0000005|BBC Two|2026-12-18T10:00:00Z|1800000000|1800|News|||1|
6|tv|Paddington 2|-|||b0000006|BBC Three|2026-12-17T10:00:00Z|1800000000|6000|Bear|||1|
CACHE

my $t = Test::Mojo->new(curfile->dirname->sibling('bridge.pl'));

my $ANN = {id => 'ann1', name => 'Ann'};
my $BOB = {id => 'bob2', name => 'Bob'};

sub mode     ($mode)          { $profile->child('mode')->spew($mode) }
sub ask      ($pid, $user)    { $t->post_ok('/api/v1/requests' => json => {pid => $pid, user => $user}) }
sub request  ($pid)           { $t->ua->get("/api/v1/requests/$pid")->res->json }
sub runs     ($pid)           { scalar grep { $_ eq "ONCE_$pid" } split /\n/, eval { $profile->child('calls')->slurp } // '' }

sub wait_for ($pid, $status) {
  my $end = time + 10;
  my $now;
  while (time < $end) {
    $now = request($pid)->{status};
    last if $now eq $status;
    Mojo::IOLoop->timer(0.05 => sub { Mojo::IOLoop->stop });
    Mojo::IOLoop->start;
  }
  is $now, $status, "$pid becomes $status";
}

subtest 'authentication' => sub {
  $t->get_ok('/api/v1/health')->status_is(200)->json_is('/ok', true);
  $t->get_ok('/api/v1/status')->status_is(401);
  $t->get_ok('/api/v1/status' => {'X-Api-Key' => 'wrong'})->status_is(401);
  $t->post_ok('/api/v1/requests' => json => {pid => 'b0000001', user => $ANN})->status_is(401);
  $t->ua->on(start => sub ($ua, $tx) { $tx->req->headers->header('X-Api-Key' => $KEY) });
  $t->get_ok('/api/v1/status')->status_is(200)->json_is('/index/tv/programmes', 6)->json_is('/downloading', undef);
  $t->get_ok('/api/v1/nothing')->status_is(404)->json_is('/error', 'Not found');
};

subtest 'browsing' => sub {
  $t->get_ok('/api/v1/programmes')->status_is(200)->json_is('/total', 6)->json_is('/programmes/0/pid', 'b0000003');
  $t->get_ok('/api/v1/programmes?limit=2&offset=5')->json_is('/total', 6)->json_is('/programmes/1', undef);
  $t->get_ok('/api/v1/programmes?q=duggee+tidy')->json_is('/total', 1)
    ->json_is('/programmes/0/show', 'Hey Duggee')->json_is('/programmes/0/season', 3)->json_is('/programmes/0/number', 4)
    ->json_is('/programmes/0/seconds', 420)->json_is('/programmes/0/status', undef);
  $t->get_ok('/api/v1/programmes?channel=BBC+One')->json_is('/total', 2);
  $t->get_ok('/api/v1/programmes?show=Hey+Duggee')->json_is('/total', 2);
  $t->get_ok('/api/v1/programmes?q=caf%C3%A9')->json_is('/programmes/0/episode', 'The Café Badge');
  $t->get_ok('/api/v1/programmes?type=../x')->status_is(400);
  $t->get_ok('/api/v1/programmes/b0000003')->json_is('/show', 'Panorama')->json_is('/season', undef);
  $t->get_ok('/api/v1/programmes/zzzzzzzz')->status_is(404);
  $t->get_ok('/api/v1/shows')->json_is('/total', 5)->json_is('/shows/1', {
    show => 'Hey Duggee', episodes => 2, latest => '2026-12-21T10:00:00Z', channel => 'CBeebies', thumbnail => undef,
  });
  $t->get_ok('/api/v1/channels')->json_is('/channels/0', {channel => 'BBC One', programmes => 2});
};

subtest 'bad requests' => sub {
  ask('../../etc', $ANN)->status_is(400);
  ask("b0000001\n", $ANN)->status_is(400);
  ask({}, $ANN)->status_is(400);
  ask('zzzzzzzz', $ANN)->status_is(404);
  ask('b0000001', undef)->status_is(400);
  ask('b0000001', {id => 'a b'})->status_is(400);
  $t->post_ok('/api/v1/requests' => json => [])->status_is(400);
  $t->post_ok('/api/v1/requests' => 'rubbish')->status_is(400);
  $t->get_ok('/api/v1/requests')->json_is('/total', 0);
};

subtest 'a request downloads once for everyone who asked' => sub {
  mode('ok');
  ask('b0000001', $ANN)->status_is(202)->json_is('/users', [$ANN]);
  wait_for('b0000001', 'downloading');
  $t->delete_ok('/api/v1/requests/b0000001?user=ann1')->status_is(409);
  ask('b0000001', $BOB)->status_is(202)->json_is('/status', 'downloading')->json_is('/users', [$ANN, $BOB]);
  wait_for('b0000001', 'completed');
  is runs('b0000001'), 1, 'one download';
  $t->get_ok('/api/v1/requests/b0000001')->json_is('/path', 'Hey_Duggee/b0000001.mp4');
  $t->get_ok('/api/v1/history')->json_is('/total', 1)->json_is('/history/0/path', 'Hey_Duggee/b0000001.mp4')
    ->json_is('/history/0/season', 3)->json_is('/history/0/number', 4);
  $t->get_ok('/api/v1/history?since=' . (time + 60))->json_is('/total', 0);
  $t->get_ok('/api/v1/programmes/b0000001')->json_is('/status', 'completed');
  ask('b0000001', $BOB)->status_is(200);
  is runs('b0000001'), 1, 'asking again does not download again';
};

subtest 'failures are explained and can be retried' => sub {
  mode('geo');
  ask('b0000002', $ANN)->status_is(202);
  wait_for('b0000002', 'failed');
  like request('b0000002')->{error}, qr/UK/, 'geo-block explained';
  is runs('b0000002'), 1, 'not retried in a loop';
  mode('fail');
  ask('b0000002', $ANN)->status_is(202)->json_is('/error', undef);
  wait_for('b0000002', 'failed');
  like request('b0000002')->{error}, qr/^No programmes are available/, 'useful line chosen';
  mode('ok');
  ask('b0000002', $ANN)->status_is(202);
  wait_for('b0000002', 'completed');
};

subtest 'films go in their own folder' => sub {
  ok -s $downloads->child('Films', 'about-this-folder.txt'), 'made in advance, and not empty';
  $profile->child('pvr_lock')->spew($$);    # Keeps requests in the queue.
  ask('b0000006', $ANN)->status_is(202);
  like $profile->child('pvr', 'ONCE_b0000006')->slurp, qr{^output-tv \Q$downloads\E/Films$}m, 'a film';
  ask('b0000004', $ANN)->status_is(202);
  unlike $profile->child('pvr', 'ONCE_b0000004')->slurp, qr/output/, 'the BBC has no page for it';
  $t->delete_ok("/api/v1/requests/$_?user=ann1")->status_is(204) for qw(b0000004 b0000006);
  $profile->child('pvr_lock')->remove;
};

subtest 'films that came another way are moved' => sub {
  my $record = sub ($pid, $name, $episode, $age, $categories) {
    my $folder = $downloads->child($pid)->make_path;
    $folder->child("$pid.$_")->spew('x') for qw(mp4 srt);
    my $history = $profile->child('download_history');
    $history->spew(($history->slurp) . Mojo::Util::encode('UTF-8', join('|', $pid, $name, $episode, 'tv', time - $age, 'hd',
      "$folder/$pid.mp4", 'original', 1, 'd', 'BBC One', $categories, ('') x 5) . "|\n"));
  };
  $record->('f0000001', 'Amélie: 50/50?', '-', 100, 'Drama,Films');
  $record->('f0000002', 'Too New', '-', 5, 'Films');
  $record->('f0000003', 'Filmsy', '-', 100, 'Factual,Films & TV');
  $record->('f0000004', 'Old', '-', 90000, 'Films');
  $downloads->child('f0000001', 'keep.txt')->spew('x');
  Mojo::IOLoop->timer(0.5 => sub { Mojo::IOLoop->stop });
  Mojo::IOLoop->start;
  my $title = 'Amélie 50 50';
  my $moved = $downloads->child('Films', Mojo::Util::encode('UTF-8', $title));
  ok -e $moved->child(Mojo::Util::encode('UTF-8', "$title f0000001.$_")), "$_ moved" for qw(mp4 srt);
  ok -e $downloads->child('f0000001', 'keep.txt'), 'other files are left alone';
  ok -e $downloads->child($_, "$_.mp4"), "$_ is left alone" for qw(f0000002 f0000003 f0000004);
  my %paths = map { $_->{pid} => $_->{path} } @{$t->ua->get('/api/v1/history')->res->json('/history')};
  is $paths{f0000001}, "Films/$title/$title f0000001.mp4", 'reported where it is now';
  is $paths{f0000002}, 'f0000002/f0000002.mp4', 'others as before';
};

subtest 'waits for a PVR run started elsewhere' => sub {
  mode('ok');
  $profile->child('pvr_lock')->spew($$);
  ask('b0000003', $ANN)->status_is(202)->json_is('/status', 'queued');
  $t->get_ok('/api/v1/status')->json_is('/pvr_running', true);
  Mojo::IOLoop->timer(0.5 => sub { Mojo::IOLoop->stop });
  Mojo::IOLoop->start;
  is runs('b0000003'), 0, 'nothing started';

  $t->delete_ok('/api/v1/requests/b0000003')->status_is(400);
  $t->delete_ok('/api/v1/requests/b0000003?user=bob2')->status_is(404);
  ask('b0000003', $BOB)->status_is(202);
  $t->delete_ok('/api/v1/requests/b0000003?user=ann1')->status_is(204);
  ok -e $profile->child('pvr', 'ONCE_b0000003'), 'still wanted by Bob';
  $t->delete_ok('/api/v1/requests/b0000003?user=bob2')->status_is(204);
  ok !-e $profile->child('pvr', 'ONCE_b0000003'), 'cancelled';
  $t->get_ok('/api/v1/requests/b0000003')->status_is(404);

  # Losing a race for the lock must not count as a failure.
  mode('busy');
  ask('b0000005', $ANN)->status_is(202);
  $profile->child('pvr_lock')->remove;
  my $end = time + 10;
  while (runs('b0000005') < 2 && time < $end) { request('b0000005') }
  cmp_ok runs('b0000005'), '>=', 2, 'tried again';
  mode('ok');
  wait_for('b0000005', 'completed');
};

subtest 'following shows' => sub {
  my $follow = sub ($pid, $user) { $t->post_ok('/api/v1/follows' => json => {pid => $pid, user => $user}) };
  $follow->('b0000001', $ANN)->status_is(201)->json_is('/show', 'Hey Duggee');
  my $id = $t->tx->res->json->{id};
  $follow->('b0000002', $BOB)->status_is(201)->json_is('/id', $id)->json_is('/users', [$ANN, $BOB]);
  my ($regex) = $profile->child('pvr', $id)->slurp =~ /^search0 (.+)$/m;
  like 'Hey Duggee: Series 12', qr/$regex/, 'matches later series';
  like 'Hey Duggee',            qr/$regex/, 'matches the bare name';
  unlike 'Hey Duggee: Behind the Scenes', qr/$regex/, 'leaves spin-offs alone';

  $follow->('b0000004', $ANN)->status_is(201);
  ($regex) = $profile->child('pvr', $t->tx->res->json->{id})->slurp =~ /^search0 (.+)$/m;
  like 'Beyoncé (Live)', qr/$regex/, 'copes with accents and brackets';

  $t->get_ok('/api/v1/follows?user=bob2')->json_is('/total', 1);
  $t->delete_ok("/api/v1/follows/$id?user=ann1")->status_is(204);
  ok -e $profile->child('pvr', $id), 'still followed by Bob';
  $t->delete_ok("/api/v1/follows/$id?user=bob2")->status_is(204);
  ok !-e $profile->child('pvr', $id), 'unfollowed';
};

subtest 'state survives a restart' => sub {
  open my $out, '-|', $^X, curfile->dirname->sibling('bridge.pl'), 'get', '-H', "X-Api-Key: $KEY", '/api/v1/requests/b0000001'
    or die $!;
  is_deeply decode_json(do { local $/; <$out> })->{users}, [$ANN, $BOB], 'requests are kept';
};

done_testing;
