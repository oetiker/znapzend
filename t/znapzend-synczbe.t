#!/usr/bin/env perl

# Tests for the synczbe=on paths of ZnapZend::ZFS (origin-first ordering,
# origin listing, seed snapshots for snapshot-less clones, rebasing of
# standalone destinations, tip alignment, and "zoned" property handling).
# These use a private stateful fake "zfs" command (made at run time under
# the build directory) which logs every command it gets, so we can check
# what the library asked ZFS to do.

use strict;
use warnings;

use FindBin;
my $buildDir;

BEGIN {
    $buildDir = shift @ARGV // $FindBin::RealBin . '/../';
}

use lib "$FindBin::Bin/../lib";
use lib "$buildDir/thirdparty/lib/perl5";

use File::Path qw(make_path remove_tree);
use Test::More;

use Mojo::Log;
use ZnapZend::ZFS;

my $tmpBase = $ENV{TMPDIR} // "$buildDir/t";
$tmpBase = $FindBin::RealBin if !-d $tmpBase || !-w $tmpBase;
my $work = "$tmpBase/znapzend-synczbe-test.$$";
make_path("$work/bin");
END { remove_tree($work) if defined($work) && -d $work; }

my $state = "$work/state";
my $log   = "$work/log";

# Fake zfs: state file lines are "ds <name> <origin|-> <zoned value> <source>"
# and "snap <name@snap>" (in creation order).
open my $fh, '>', "$work/bin/zfs" or die "Cannot write fake zfs: $!";
print $fh <<'EOF_ZFS';
#!/usr/bin/env perl
use strict; use warnings;
my ($state, $log) = ($ENV{FAKEZFS_STATE}, $ENV{FAKEZFS_LOG});
open my $l, '>>', $log or die; print $l "zfs @ARGV\n"; close $l;
my (%ds, @ds, @snap);
if (open my $s, '<', $state) {
    while (<$s>) {
        chomp;
        my ($t, @f) = split / /;
        if ($t eq 'ds') { push @ds, $f[0]; $ds{$f[0]} = [@f[1..3]]; }
        elsif ($t eq 'snap') { push @snap, $f[0]; }
    }
    close $s;
}
sub save {
    open my $s, '>', $state or die;
    print $s "ds $_ @{$ds{$_}}\n" for @ds;
    print $s "snap $_\n" for @snap;
    close $s;
}
my $cmd = shift @ARGV;
my @a = @ARGV;
if ($cmd eq 'list') {
    my $target = $a[-1];
    if (grep { $_ eq 'snapshot' } @a) {
        if (grep { $_ eq '-s' } @a) {
            print "$_\n" for grep { /^\Q$target\E@/ } @snap;
        } else {
            print "$_\n" for grep { $_ eq $target } @snap;
        }
    } elsif (grep { $_ eq 'name,origin' } @a) {
        for my $d (@ds) {
            next if $d ne $target && $d !~ m{^\Q$target\E/[^/]+$};
            print "$d\t$ds{$d}[0]\n";
        }
    } else {
        print "$_\n" for grep { $_ eq $target } @ds;
    }
} elsif ($cmd eq 'get') {
    my $prop = $a[-2]; my $d = $a[-1];
    exit 1 if !$ds{$d};
    if ($prop eq 'origin') { print "$ds{$d}[0]\n"; }
    elsif ($prop eq 'zoned') { print "$ds{$d}[1]\t$ds{$d}[2]\n"; }
} elsif ($cmd eq 'set') {
    my ($kv, $d) = @a; my ($k, $v) = split /=/, $kv, 2;
    exit 0 if $k ne "zoned";
    exit 1 if !$ds{$d};
    $ds{$d}[1] = $v; $ds{$d}[2] = 'local'; save();
} elsif ($cmd eq 'inherit') {
    my $d = $a[-1]; exit 1 if !$ds{$d};
    $ds{$d}[1] = 'off'; $ds{$d}[2] = 'inherited'; save();
} elsif ($cmd eq 'rename') {
    my ($from, $to) = @a;
    exit 1 if !$ds{$from} || $ds{$to};
    $ds{$to} = delete $ds{$from};
    $_ = ($_ eq $from ? $to : $_) for @ds;
    $_ =~ s/^\Q$from\E@/$to@/ for @snap;
    save();
} elsif ($cmd eq 'clone') {
    my ($snap, $to) = @a;
    exit 1 if $ds{$to} || !grep { $_ eq $snap } @snap;
    push @ds, $to; $ds{$to} = [$snap, 'off', 'default']; save();
} elsif ($cmd eq 'promote') {
    my $d = $a[-1]; exit 1 if !$ds{$d};
    $ds{$d}[0] = '-'; save();
} elsif ($cmd eq 'snapshot') {
    push @snap, $a[-1]; save();
} elsif ($cmd eq 'send') {
    print "STREAM @a\n";
} elsif ($cmd eq 'recv' || $cmd eq 'receive') {
    my $in = join '', <STDIN>;
    open my $r, '>>', "$ENV{FAKEZFS_LOG}.recv" or die; print $r "recv @a <- $in"; close $r;
}
exit 0;
EOF_ZFS
close $fh;
chmod 0755, "$work/bin/zfs";

$ENV{PATH} = "$work/bin:$ENV{PATH}";
$ENV{FAKEZFS_STATE} = $state;
$ENV{FAKEZFS_LOG}   = $log;

sub setState {
    open my $s, '>', $state or die;
    print $s "$_\n" for @_;
    close $s;
    unlink $log, "$log.recv";
}

sub logText {
    return '' if !open my $l, '<', $log;
    local $/ = undef;
    my $t = <$l>;
    close $l;
    return $t;
}

sub recvText {
    return '' if !open my $l, '<', "$log.recv";
    local $/ = undef;
    my $t = <$l>;
    close $l;
    return $t;
}

my $zfs = ZnapZend::ZFS->new(
    rootExec => '', zLog => Mojo::Log->new(level => 'fatal'),
    debug => 0, noaction => 0, recvu => 0, sendRaw => 0,
    skipIntermediates => 1,
);

### Ordering and origin listing
setState(
    'ds tank/ROOT - off default',
    'ds tank/ROOT/a - off default',
    'snap tank/ROOT/a@s1',
    'ds tank/ROOT/b tank/ROOT/a@s1 off default',
    'snap tank/ROOT/b@s2',
    'ds tank/ROOT/c tank/ROOT/b@s2 off default',
    'ds tank/ROOT/d - off default',
);

is_deeply($zfs->sortDataSetsOriginsFirst([qw(tank/ROOT/c tank/ROOT/b tank/ROOT/a tank/ROOT/d)]),
    [qw(tank/ROOT/a tank/ROOT/d tank/ROOT/b tank/ROOT/c)],
    'sortDataSetsOriginsFirst puts origin datasets before their clones');

is_deeply($zfs->sortDataSetsOriginsFirst([qw(tank/ROOT/a tank/ROOT/b)]),
    [qw(tank/ROOT/a tank/ROOT/b)], 'sortDataSetsOriginsFirst keeps already sorted order');

is_deeply($zfs->sortDataSetsOriginsFirst([qw(tank/ROOT/x tank/ROOT/d)]),
    [qw(tank/ROOT/x tank/ROOT/d)], 'sortDataSetsOriginsFirst keeps order of unrelated datasets');

my $origins = $zfs->listDataSetOrigins('tank/ROOT');
is($origins->{'tank/ROOT/b'}, 'tank/ROOT/a@s1', 'listDataSetOrigins reports origin of a clone');
ok(exists($origins->{'tank/ROOT/a'}) && !defined($origins->{'tank/ROOT/a'}),
    'listDataSetOrigins reports undef origin for a history owner');

### Seed snapshot for a snapshot-less source clone
setState(
    'ds tank/ROOT/a - off default',
    'snap tank/ROOT/a@s1',
    'ds tank/ROOT/new tank/ROOT/a@s1 off default',
    'ds backup/ROOT/a - off default',
    'snap backup/ROOT/a@s1',
);
$zfs->sendRecvSnapshots('tank/ROOT/new', 'backup/ROOT/new', 'dst_a',
    'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'on');
like(logText(), qr{^zfs snapshot tank/ROOT/new\@znapzend-synczbe-\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$}m,
    'synczbe=on: a snapshot-less clone gets a seed snapshot');

setState(
    'ds tank/ROOT/a - off default',
    'snap tank/ROOT/a@s1',
    'ds tank/ROOT/new tank/ROOT/a@s1 off default',
    'ds backup/ROOT/a - off default',
    'snap backup/ROOT/a@s1',
);
$zfs->sendRecvSnapshots('tank/ROOT/new', 'backup/ROOT/new', 'dst_a',
    'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'off');
unlike(logText(), qr/^zfs snapshot /m, 'synczbe=off: no seed snapshot is made');

### New destination of a clone is made by cloning the origin snapshot
setState(
    'ds tank/ROOT/a - off default',
    'snap tank/ROOT/a@s1',
    'ds tank/ROOT/b tank/ROOT/a@s1 off default',
    'snap tank/ROOT/b@s1',
    'snap tank/ROOT/b@s2',
    'ds backup/ROOT - off default',
    'ds backup/ROOT/a - off default',
    'snap backup/ROOT/a@s1',
);
$zfs->sendRecvSnapshots('tank/ROOT/b', 'backup/ROOT/b', 'dst_a',
    'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'on');
like(logText(), qr{^zfs clone backup/ROOT/a\@s1 backup/ROOT/b$}m,
    'synczbe=on: missing destination of a clone is cloned from origin snapshot');
like(logText(), qr{^zfs send .*-I .*tank/ROOT/b\@s2}m,
    'synczbe=on: increments are sent with -I even with skipIntermediates');

### Rebasing a standalone destination, with "zoned" handling
setState(
    'ds tank/ROOT/a - off default',
    'snap tank/ROOT/a@s1',
    'ds tank/ROOT/b tank/ROOT/a@s1 off default',
    'snap tank/ROOT/b@s1',
    'snap tank/ROOT/b@s2',
    'ds backup/ROOT - on local',
    'ds backup/ROOT/a - on inherited',
    'snap backup/ROOT/a@s1',
    'ds backup/ROOT/b - on inherited',
    'snap backup/ROOT/b@s1',
);
$zfs->sendRecvSnapshots('tank/ROOT/b', 'backup/ROOT/b', 'dst_a',
    'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'on');
my $t = logText();
like($t, qr{^zfs rename backup/ROOT/b backup/ROOT/b\.bak$}m,
    'synczbe=on: standalone destination of a clone is moved to .bak');
like($t, qr{^zfs clone backup/ROOT/a\@s1 backup/ROOT/b$}m,
    'synczbe=on: rebased destination is cloned from the origin snapshot');
like($t, qr{^zfs set zoned=off backup/ROOT$}m,
    'synczbe=on: zoned property of the destination parent is disarmed');
like($t, qr{^zfs set zoned=on backup/ROOT$}m,
    'synczbe=on: zoned property of the destination parent is restored');
ok(index($t, 'zfs set zoned=off backup/ROOT') < index($t, 'zfs rename backup/ROOT/b'),
    'zoned is disarmed before the rename');
open my $st, '<', $state or die;
my $stateText = do { local $/; <$st> };
close $st;
like($stateText, qr{^ds backup/ROOT - on local$}m, 'zoned=on (local) is back as it was');

### Rebase is not done when origin snapshot is not on destination
setState(
    'ds tank/ROOT/a - off default',
    'snap tank/ROOT/a@s1',
    'ds tank/ROOT/b tank/ROOT/a@s1 off default',
    'snap tank/ROOT/b@s2',
    'ds backup/ROOT - off default',
    'ds backup/ROOT/b - off default',
    'snap backup/ROOT/b@other',
);
eval {
    $zfs->sendRecvSnapshots('tank/ROOT/b', 'backup/ROOT/b', 'dst_a',
        'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'on');
};
unlike(logText(), qr{^zfs rename .*\.bak}m,
    'synczbe=on: no rebase if the origin snapshot is not on destination');

### Clone whose origin dataset is not on destination yet is postponed
$zfs->getDstDataSetForSrcDataSet(sub { my $d = shift; $d =~ s/^tank/backup/; return $d; });
setState(
    'ds tank/ROOT/a - off default',
    'snap tank/ROOT/a@s1',
    'ds tank/ROOT/b tank/ROOT/a@s1 off default',
    'snap tank/ROOT/b@s2',
    'ds backup/ROOT - off default',
);
eval {
    $zfs->sendRecvSnapshots('tank/ROOT/b', 'backup/ROOT/b', 'dst_a',
        'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'on');
};
my $deferErr = $@;
ok($zfs->isSynczbeDeferred($deferErr), 'synczbe=on: clone is postponed if its origin is not on destination yet');
ok(!$zfs->isSynczbeDeferred('some other error'), 'isSynczbeDeferred ignores other errors');
unlike(recvText(), qr/./, 'postponed clone is not sent as a standalone copy');
$zfs->getDstDataSetForSrcDataSet(sub { return undef; });

### Ambiguous layout on destination is refused with an explanation
setState(
    'ds tank/ROOT/n - off default',
    'snap tank/ROOT/n@s9',
    'ds backup/ROOT - off default',
    'ds backup/ROOT/x - off default',
    'snap backup/ROOT/x@x1',
    'ds backup/ROOT/y - off default',
    'snap backup/ROOT/y@y1',
);
eval {
    $zfs->sendRecvSnapshots('tank/ROOT/n', 'backup/ROOT/n', 'dst_a',
        'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'on');
};
like($@, qr/ambiguous layout on destination.*backup\/ROOT\/x, backup\/ROOT\/y/,
    'synczbe=on: several history owners on destination are refused with a message');
unlike(recvText(), qr/./, 'ambiguous layout: nothing is received');

### Layout of a boot environment with children (parent, child, grandchild)
# Each dataset is processed separately, the same way as top-level ones;
# the clones of children are made from the origin snapshots of the
# matching children of the previous environment (see znapzendzetup manual).
$zfs->getDstDataSetForSrcDataSet(sub { my $d = shift; $d =~ s/^tank/backup/; return $d; });
setState(
    'ds tank/ROOT - off default',
    'ds tank/ROOT/rootfs-1 - off default',
    'snap tank/ROOT/rootfs-1@up1',
    'ds tank/ROOT/rootfs-1/var - off default',
    'snap tank/ROOT/rootfs-1/var@up1',
    'ds tank/ROOT/rootfs-1/var/pkg - off default',
    'snap tank/ROOT/rootfs-1/var/pkg@up1',
    'ds tank/ROOT/rootfs-2 tank/ROOT/rootfs-1@up1 off default',
    'snap tank/ROOT/rootfs-2@s2',
    'ds tank/ROOT/rootfs-2/var tank/ROOT/rootfs-1/var@up1 off default',
    'snap tank/ROOT/rootfs-2/var@s2',
    'ds tank/ROOT/rootfs-2/var/pkg tank/ROOT/rootfs-1/var/pkg@up1 off default',
    'snap tank/ROOT/rootfs-2/var/pkg@s2',
    'ds backup/ROOT - off default',
    'ds backup/ROOT/rootfs-1 - off default',
    'snap backup/ROOT/rootfs-1@up1',
    'ds backup/ROOT/rootfs-1/var - off default',
    'snap backup/ROOT/rootfs-1/var@up1',
    'ds backup/ROOT/rootfs-1/var/pkg - off default',
    'snap backup/ROOT/rootfs-1/var/pkg@up1',
);
my @tree = map { "tank/ROOT/$_" } qw(rootfs-2/var/pkg rootfs-2/var rootfs-2 rootfs-1/var/pkg rootfs-1/var rootfs-1);
my $sortedTree = $zfs->sortDataSetsOriginsFirst(\@tree);
my %pos = map { $sortedTree->[$_] => $_ } 0 .. $#$sortedTree;
ok($pos{'tank/ROOT/rootfs-1'} < $pos{'tank/ROOT/rootfs-2'}
    && $pos{'tank/ROOT/rootfs-1/var'} < $pos{'tank/ROOT/rootfs-2/var'}
    && $pos{'tank/ROOT/rootfs-1/var/pkg'} < $pos{'tank/ROOT/rootfs-2/var/pkg'},
    'parent, child and grandchild origins are sorted before their clones');

for my $ds (qw(rootfs-2 rootfs-2/var rootfs-2/var/pkg)) {
    eval {
        $zfs->sendRecvSnapshots("tank/ROOT/$ds", "backup/ROOT/$ds", 'dst_a',
            'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'on');
    };
    is($@, '', "synczbe=on: $ds is processed without errors");
}
for my $ds (qw(rootfs-2 rootfs-2/var rootfs-2/var/pkg)) {
    (my $o = $ds) =~ s/^rootfs-2/rootfs-1/;
    like(logText(), qr{^zfs clone backup/ROOT/\Q$o\E\@up1 backup/ROOT/\Q$ds\E$}m,
        "synczbe=on: destination $ds is cloned from the origin snapshot of its counterpart");
}
$zfs->getDstDataSetForSrcDataSet(sub { return undef; });

### Non-synczbe: no cloning, renaming, promoting, zoned changes
setState(
    'ds tank/ROOT/a - off default',
    'snap tank/ROOT/a@s1',
    'ds tank/ROOT/b tank/ROOT/a@s1 off default',
    'snap tank/ROOT/b@s1',
    'ds backup/ROOT - on local',
);
eval {
    $zfs->sendRecvSnapshots('tank/ROOT/b', 'backup/ROOT/b', 'dst_a',
        'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'off');
};
unlike(logText(), qr{^zfs (clone|rename|promote|set zoned|inherit) }m,
    'synczbe=off: no clone/rename/promote/zoned changes are made');

done_testing();
