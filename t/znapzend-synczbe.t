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
# and "snap <name@snap> [guid]" (in creation order; the default GUID is the
# short snapshot name, so same-named snapshots look like replicas unless a
# test gives them explicit different GUIDs).
open my $fh, '>', "$work/bin/zfs" or die "Cannot write fake zfs: $!";
print $fh <<'EOF_ZFS';
#!/usr/bin/env perl
use strict; use warnings;
my ($state, $log) = ($ENV{FAKEZFS_STATE}, $ENV{FAKEZFS_LOG});
open my $l, '>>', $log or die; print $l "zfs @ARGV\n"; close $l;
my (%ds, @ds, @snap, %guid);
if (open my $s, '<', $state) {
    while (<$s>) {
        chomp;
        my ($t, @f) = split / /;
        if ($t eq 'ds') { push @ds, $f[0]; $ds{$f[0]} = [@f[1..3]]; }
        elsif ($t eq 'snap') { push @snap, $f[0]; $guid{$f[0]} = $f[1] if defined $f[1]; }
    }
    close $s;
}
sub guidOf { my $n = shift; return $guid{$n} // ($n =~ /@(.*)$/)[0]; }
sub save {
    open my $s, '>', $state or die;
    print $s "ds $_ @{$ds{$_}}\n" for @ds;
    print $s "snap $_" . (defined $guid{$_} ? " $guid{$_}" : '') . "\n" for @snap;
    close $s;
}
my $cmd = shift @ARGV;
my @a = @ARGV;
if ($cmd eq 'list') {
    my $target = $a[-1];
    if (grep { $_ eq 'snapshot' } @a) {
        if (grep { $_ eq 'name,guid' } @a) {
            my $rec = grep { $_ eq '-r' } @a;
            for my $n (grep { $rec ? /^\Q$target\E[\/@]/ : /^\Q$target\E@/ } @snap) {
                print "$n\t" . guidOf($n) . "\n";
            }
        } elsif (grep { $_ eq '-s' } @a) {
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
        my $rec = grep { $_ eq '-r' } @a;
        print "$_\n" for grep { $_ eq $target || ($rec && /^\Q$target\E\//) } @ds;
    }
} elsif ($cmd eq 'get') {
    my $prop = $a[-2]; my $d = $a[-1];
    if ($prop eq 'guid') { exit 1 if !grep { $_ eq $d } @snap; print guidOf($d) . "\n"; exit 0; }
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
    for (@snap) {
        my $old = $_;
        s/^\Q$from\E@/$to@/;
        $guid{$_} = delete $guid{$old} if $_ ne $old && exists $guid{$old};
    }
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
    'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'on', '', '', 1);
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
    'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'off', '', '', 1);
unlike(logText(), qr/^zfs snapshot /m, 'synczbe=off: no seed snapshot is made');

### New destination of a clone is made by an origin-aware receive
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
    'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'on', '', '', 1);
unlike(logText(), qr{^zfs clone backup/ROOT/a\@s1 backup/ROOT/b$}m,
    'synczbe=on: missing destination of a clone is not pre-created');
like(recvText(), qr{recv .* -o origin=backup/ROOT/a\@s1 backup/ROOT/b},
    'synczbe=on: missing destination is created by an origin-aware receive');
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
    'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'on', '', '', 1);
my $t = logText();
like($t, qr{^zfs rename backup/ROOT/b backup/ROOT/b\.bak$}m,
    'synczbe=on: standalone destination of a clone is moved to .bak');
like(recvText(), qr{recv .* -o origin=backup/ROOT/a\@s1 backup/ROOT/b},
    'synczbe=on: rebased destination is created by an origin-aware receive');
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
        'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'on', '', '', 1);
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
        'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'on', '', '', 1);
};
my $deferErr = $@;
ok($zfs->isSynczbeDeferred($deferErr), 'synczbe=on: clone is postponed if its origin is not on destination yet');
ok(!$zfs->isSynczbeDeferred('some other error'), 'isSynczbeDeferred ignores other errors');
unlike(recvText(), qr/./, 'postponed clone is not sent as a standalone copy');
$zfs->getDstDataSetForSrcDataSet(sub { return undef; });

### Unrelated families on destination do not make a new family ambiguous
# (snapshot names are the same in all of them, GUIDs are not)
setState(
    'ds tank/ROOT/n - off default',
    'snap tank/ROOT/n@s9 gn9',
    'ds backup/ROOT - off default',
    'ds backup/ROOT/x - off default',
    'snap backup/ROOT/x@s9 gx9',
    'ds backup/ROOT/y - off default',
    'snap backup/ROOT/y@s9 gy9',
);
eval {
    $zfs->sendRecvSnapshots('tank/ROOT/n', 'backup/ROOT/n', 'dst_a',
        'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'on', '', '', 1);
};
is($@, '', 'synczbe=on: a new family beside unrelated ones is not refused');
unlike(logText(), qr/^zfs (clone|promote|rename) /m,
    'new family: no clone, promote or rename of other families\' datasets');
like(recvText(), qr/recv .*backup\/ROOT\/n/, 'new family: full copy is received');

### Same-named snapshots of other families are not used to clone
setState(
    'ds tank/ROOT/debian-2 - off default',
    'snap tank/ROOT/debian-2@t1 gd1',
    'snap tank/ROOT/debian-2@t2 gd2',
    'ds backup/ROOT - off default',
    'ds backup/ROOT/freebsd-1 - off default',
    'snap backup/ROOT/freebsd-1@t1 gf1',
    'snap backup/ROOT/freebsd-1@t2 gf2',
    'ds backup/ROOT/debian-1 - off default',
    'snap backup/ROOT/debian-1@t1 gd1',
);
$zfs->sendRecvSnapshots('tank/ROOT/debian-2', 'backup/ROOT/debian-2', 'dst_a',
    'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'on', '', '', 1);
like(logText(), qr{^zfs clone backup/ROOT/debian-1\@t1 backup/ROOT/debian-2$}m,
    'sibling fallback picks the dataset sharing the GUID, not the other family');
unlike(logText(), qr{^zfs (clone|promote|rename|set|inherit|destroy) .*freebsd}m, 'other family is not touched');

### Several copies sharing the very same snapshot are ambiguous
setState(
    'ds tank/ROOT/n - off default',
    'snap tank/ROOT/n@s9 gn9',
    'ds backup/ROOT - off default',
    'ds backup/ROOT/x - off default',
    'snap backup/ROOT/x@s9 gn9',
    'ds backup/ROOT/y - off default',
    'snap backup/ROOT/y@s9 gn9',
);
eval {
    $zfs->sendRecvSnapshots('tank/ROOT/n', 'backup/ROOT/n', 'dst_a',
        'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'on', '', '', 1);
};
like($@, qr/ambiguous layout on destination.*backup\/ROOT\/x, backup\/ROOT\/y/,
    'synczbe=on: several related datasets on destination are refused with a message');
unlike(recvText(), qr/./, 'ambiguous layout: nothing is received');

### Origin snapshot promoted to another dataset on destination is found by GUID
setState(
    'ds tank/ROOT/a - off default',
    'snap tank/ROOT/a@s1 gs1',
    'ds tank/ROOT/b tank/ROOT/a@s1 off default',
    'snap tank/ROOT/b@s2 gs2',
    'ds backup/ROOT - off default',
    'ds backup/ROOT/zz - off default',
    'snap backup/ROOT/zz@renamed gs1',
);
$zfs->sendRecvSnapshots('tank/ROOT/b', 'backup/ROOT/b', 'dst_a',
    'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'on', '', '', 1);
like(recvText(), qr{recv .* -o origin=backup/ROOT/zz\@renamed backup/ROOT/b},
    'origin snapshot is found by GUID and used for receive despite other names');

### A name-matching snapshot with another GUID is not the origin
setState(
    'ds tank/ROOT/a - off default',
    'snap tank/ROOT/a@s1 gs1',
    'ds tank/ROOT/b tank/ROOT/a@s1 off default',
    'snap tank/ROOT/b@s2 gs2',
    'ds backup/ROOT - off default',
    'ds backup/ROOT/a - off default',
    'snap backup/ROOT/a@s1 gOTHER',
);
$zfs->sendRecvSnapshots('tank/ROOT/b', 'backup/ROOT/b', 'dst_a',
    'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'on', '', '', 1);
unlike(logText(), qr{^zfs clone }m,
    'same-named snapshot with a different GUID is not used for cloning');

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
            'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'on', '', '', 1);
    };
    is($@, '', "synczbe=on: $ds is processed without errors");
}
for my $ds (qw(rootfs-2 rootfs-2/var rootfs-2/var/pkg)) {
    (my $o = $ds) =~ s/^rootfs-2/rootfs-1/;
    like(recvText(), qr{recv .* -o origin=backup/ROOT/\Q$o\E\@up1 backup/ROOT/\Q$ds\E},
        "synczbe=on: destination $ds is received as a clone of its counterpart");
}
$zfs->getDstDataSetForSrcDataSet(sub { return undef; });

### A rebase leftover ".bak" on destination is not a candidate to clone from
setState(
    'ds tank/ROOT/up9f3 - off default',
    'snap tank/ROOT/up9f3@t1 gk1',
    'snap tank/ROOT/up9f3@t2 gk2',
    'ds backup/ROOT - off default',
    'ds backup/ROOT/old.bak - off default',
    'snap backup/ROOT/old.bak@t1 gk1',
);
$zfs->sendRecvSnapshots('tank/ROOT/up9f3', 'backup/ROOT/up9f3', 'dst_a',
    'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'on', '', '', 1);
unlike(logText(), qr{^zfs (clone|promote|rename) }m,
    '.bak leftover on destination (no such dataset on source) is not used');

### A missing child history owner can be based on its counterpart under another boot environment
$zfs->getDstDataSetForSrcDataSet(sub { my $d = shift; $d =~ s/^tank/backup/; return $d; });
setState(
    'ds tank/ROOT - off default',
    'ds tank/ROOT/rootfs-1 - off default',
    'ds tank/ROOT/rootfs-1/var - off default',
    'snap tank/ROOT/rootfs-1/var@up1 gvar1',
    'ds tank/ROOT/rootfs-2 - off default',
    'ds tank/ROOT/rootfs-2/var - off default',
    'snap tank/ROOT/rootfs-2/var@up1 gvar1',
    'snap tank/ROOT/rootfs-2/var@up2 gvar2',
    'ds backup/ROOT - off default',
    'ds backup/ROOT/rootfs-1 - off default',
    'ds backup/ROOT/rootfs-1/var - off default',
    'snap backup/ROOT/rootfs-1/var@up1 gvar1',
    'ds backup/ROOT/rootfs-2 - off default',
);
eval {
    $zfs->sendRecvSnapshots('tank/ROOT/rootfs-2/var', 'backup/ROOT/rootfs-2/var', 'dst_a',
        'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'on', '', '', 0);
};
is($@, '', 'missing child history owner is recovered from a matching sibling child');
like(logText(), qr{^zfs clone backup/ROOT/rootfs-1/var\@up1 backup/ROOT/rootfs-2/var$}m,
    'missing child history owner is cloned from its counterpart under another boot environment');
like(logText(), qr{^zfs promote backup/ROOT/rootfs-2/var$}m,
    'new child history owner is promoted');
like(recvText(), qr{recv .*backup/ROOT/rootfs-2/var},
    'new child history owner receives its increment');
$zfs->getDstDataSetForSrcDataSet(sub { return undef; });

### A deeply nested missing history owner is based on the configured backup-set root
$zfs->getDstDataSetForSrcDataSet(sub {
    my $d = shift;
    return undef if $d !~ /^tank\/ROOT(?:\/|$)/;
    $d =~ s/^tank\/ROOT/backup\/ROOT/;
    return $d;
});
setState(
    'ds tank/ROOT - off default',
    'ds tank/ROOT/rootfs-1 - off default',
    'ds tank/ROOT/rootfs-1/var - off default',
    'ds tank/ROOT/rootfs-1/var/pkg - off default',
    'ds tank/ROOT/rootfs-1/var/pkg/cache - off default',
    'snap tank/ROOT/rootfs-1/var/pkg/cache@up1 gcache1',
    'ds tank/ROOT/rootfs-2 - off default',
    'ds tank/ROOT/rootfs-2/var - off default',
    'ds tank/ROOT/rootfs-2/var/pkg - off default',
    'ds tank/ROOT/rootfs-2/var/pkg/cache - off default',
    'snap tank/ROOT/rootfs-2/var/pkg/cache@up1 gcache1',
    'snap tank/ROOT/rootfs-2/var/pkg/cache@up2 gcache2',
    'ds backup/ROOT - off default',
    'ds backup/ROOT/rootfs-1 - off default',
    'ds backup/ROOT/rootfs-1/var - off default',
    'ds backup/ROOT/rootfs-1/var/pkg - off default',
    'ds backup/ROOT/rootfs-1/var/pkg/cache - off default',
    'snap backup/ROOT/rootfs-1/var/pkg/cache@up1 gcache1',
    'ds backup/ROOT/rootfs-2 - off default',
    'ds backup/ROOT/rootfs-2/var - off default',
    'ds backup/ROOT/rootfs-2/var/pkg - off default',
);
$zfs->sendRecvSnapshots('tank/ROOT/rootfs-2/var/pkg/cache',
    'backup/ROOT/rootfs-2/var/pkg/cache', 'dst_a',
    'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'on', '', '', 0);
like(logText(), qr{^zfs clone backup/ROOT/rootfs-1/var/pkg/cache\@up1 backup/ROOT/rootfs-2/var/pkg/cache$}m,
    'deeply nested history owner is cloned from the matching dataset in another boot environment');
like(logText(), qr{^zfs promote backup/ROOT/rootfs-2/var/pkg/cache$}m,
    'deeply nested history owner is promoted');
like(recvText(), qr{recv .*backup/ROOT/rootfs-2/var/pkg/cache},
    'deeply nested history owner receives its increment');
$zfs->getDstDataSetForSrcDataSet(sub { return undef; });

### An empty destination deep child clone is replaced by an origin-aware receive
$zfs->getDstDataSetForSrcDataSet(sub {
    my $d = shift;
    return undef if $d !~ /^tank\/ROOT(?:\/|$)/;
    $d =~ s/^tank\/ROOT/backup\/ROOT/;
    return $d;
});
setState(
    'ds tank/ROOT - off default',
    'ds tank/ROOT/rootfs-2 - off default',
    'ds tank/ROOT/rootfs-2/var - off default',
    'ds tank/ROOT/rootfs-2/var/pkg - off default',
    'ds tank/ROOT/rootfs-2/var/pkg/cache - off default',
    'snap tank/ROOT/rootfs-2/var/pkg/cache@common gcache1',
    'ds tank/ROOT/rootfs-1 - off default',
    'ds tank/ROOT/rootfs-1/var - off default',
    'ds tank/ROOT/rootfs-1/var/pkg - off default',
    'ds tank/ROOT/rootfs-1/var/pkg/cache tank/ROOT/rootfs-2/var/pkg/cache@common off default',
    'snap tank/ROOT/rootfs-1/var/pkg/cache@child1 gcache2',
    'snap tank/ROOT/rootfs-1/var/pkg/cache@child2 gcache3',
    'ds backup/ROOT - off default',
    'ds backup/ROOT/rootfs-2 - off default',
    'ds backup/ROOT/rootfs-2/var - off default',
    'ds backup/ROOT/rootfs-2/var/pkg - off default',
    'ds backup/ROOT/rootfs-2/var/pkg/cache - off default',
    'snap backup/ROOT/rootfs-2/var/pkg/cache@common gcache1',
    'ds backup/ROOT/rootfs-1 - off default',
    'ds backup/ROOT/rootfs-1/var - off default',
    'ds backup/ROOT/rootfs-1/var/pkg - off default',
    'ds backup/ROOT/rootfs-1/var/pkg/cache backup/ROOT/rootfs-2/var/pkg/cache@common off default',
);
eval {
    $zfs->sendRecvSnapshots('tank/ROOT/rootfs-1/var/pkg/cache',
        'backup/ROOT/rootfs-1/var/pkg/cache', 'dst_a',
        'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'on', '', '', 0);
};
is($@, '', 'empty destination deep child clone is recreated without an error');
like(logText(), qr{^zfs rename backup/ROOT/rootfs-1/var/pkg/cache backup/ROOT/rootfs-1/var/pkg/cache\.bak$}m,
    'empty destination deep child clone is preserved as a backup before recreation');
like(recvText(), qr{recv .* -o origin=backup/ROOT/rootfs-2/var/pkg/cache\@common backup/ROOT/rootfs-1/var/pkg/cache},
    'deep source child clone is recreated with an origin-aware receive');
$zfs->getDstDataSetForSrcDataSet(sub { return undef; });

### A new child with no origin: not created from scratch without autoCreation
setState(
    'ds tank/ROOT/rootfs-2 - off default',
    'snap tank/ROOT/rootfs-2@t1 gn1',
    'ds tank/ROOT/rootfs-2/newchild - off default',
    'snap tank/ROOT/rootfs-2/newchild@t1 gn2',
    'ds backup/ROOT - off default',
    'ds backup/ROOT/rootfs-2 - off default',
    'snap backup/ROOT/rootfs-2@t1 gn1',
);
eval {
    $zfs->sendRecvSnapshots('tank/ROOT/rootfs-2/newchild', 'backup/ROOT/rootfs-2/newchild', 'dst_a',
        'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'on', '', '', 0);
};
like($@, qr/^NOT CREATED\(synczbe\): .*autoCreation is not enabled/,
    'new child without origin, autoCreation off: refused with a clear error');
unlike(recvText(), qr/recv/, 'new child, autoCreation off: nothing is received');
ok($zfs->isSynczbeNotCreated($@), 'the error is recognized as "not created"');

eval {
    $zfs->sendRecvSnapshots('tank/ROOT/rootfs-2/newchild', 'backup/ROOT/rootfs-2/newchild', 'dst_a',
        'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'on', '', '', 1);
};
is($@, '', 'new child, autoCreation on: no error');
like(recvText(), qr{recv .*backup/ROOT/rootfs-2/newchild},
    'new child, autoCreation on: sent as a new dataset');

### A source family named "*.bak" is handled like any other (random suffixes too)
setState(
    'ds tank/ROOT/debian.bak - off default',
    'snap tank/ROOT/debian.bak@t1 gb1',
    'ds tank/ROOT/debian.bak.x7Qz tank/ROOT/debian.bak@t1 off default',
    'snap tank/ROOT/debian.bak.x7Qz@t2 gb2',
    'ds backup/ROOT - off default',
    'ds backup/ROOT/debian.bak - off default',
    'snap backup/ROOT/debian.bak@t1 gb1',
);
$zfs->sendRecvSnapshots('tank/ROOT/debian.bak.x7Qz', 'backup/ROOT/debian.bak.x7Qz', 'dst_a',
    'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'on', '', '', 1);
like(recvText(), qr{recv .* -o origin=backup/ROOT/debian\.bak\@t1 backup/ROOT/debian\.bak\.x7Qz},
    'source family named like .bak, with a random suffix, is received from its origin');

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
        'off', '1G', 'off', '1G', qr/.*/, undef, undef, 'off', '', '', 1);
};
unlike(logText(), qr{^zfs (clone|rename|promote|set zoned|inherit) }m,
    'synczbe=off: no clone/rename/promote/zoned changes are made');

done_testing();

1;
