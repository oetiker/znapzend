#!/usr/bin/env perl

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/../thirdparty/lib/perl5";

BEGIN {
    unshift @INC, sub {
        my (undef, $filename) = @_;
        return () if $filename ne 'ZnapZend.pm';
        my ($found) = grep { -e $_ } map { "$_/$filename" } grep { !ref } @INC;
        return () if !$found;

        open my $fh, '<', $found or die "Can't read module file $found\n";
        local $/ = undef;
        my $module_text = <$fh>;
        close $fh;
        $module_text =~ s/(.*?package\s+\S+)(.*)__END__/$1sub classWrapper {$2} classWrapper();/s;
        $module_text =~ s/^[ \t]*my\s+(\$sendRecvCleanup\s*=\s*sub.*)$/our $1/gm;
        open $fh, '<', \$module_text;
        $INC{$filename} = $found;
        return $fh;
    };
}

use Test::More;
use ZnapZend;

{
    package ZnapZendTest::Log;
    sub new { bless { messages => [] }, shift }
    sub debug { push @{$_[0]->{messages}}, $_[1] }
    sub info  { push @{$_[0]->{messages}}, $_[1] }
    sub warn  { push @{$_[0]->{messages}}, $_[1] }
}

{
    package ZnapZendTest::ZFS;
    sub new { bless { snapshotQueries => [], destroyed => [], propertyQueries => [] }, shift }
    sub dataSetExists { return $_[1] eq 'backup/ROOT' }
    sub getDataSetProperties {
        my ($self, @args) = @_;
        push @{$self->{propertyQueries}}, \@args;
        return $self->{effectiveProperties} || [];
    }
    sub sendRecvSnapshots { die "NOT CREATED(synczbe): new child has no origin; autoCreation is not enabled\n" }
    sub isSynczbeNotCreated { return "$_[1]" =~ /^NOT CREATED\(synczbe\):/ }
    sub isSynczbeDeferred { return 0 }
    sub listSnapshots {
        my ($self, $dataset) = @_;
        push @{$self->{snapshotQueries}}, $dataset;
        return [$dataset . '@old'] if $dataset eq 'tank/ROOT/newchild';
        return [];
    }
    sub mostRecentCommonSnapshot { return undef }
    sub destroySnapshots { push @{$_[0]->{destroyed}}, [@{$_[1]}] }
}

{
    package ZnapZendTest::Time;
    sub getSnapshotsToDestroy { return $_[1] }
}

my $log = ZnapZendTest::Log->new;
my $zfs = ZnapZendTest::ZFS->new;
my $znapzend = ZnapZend->new(
    zLog => $log,
    zZfs => $zfs,
    zTime => bless({}, 'ZnapZendTest::Time'),
    autoCreation => 0,
);
my $backupSet = {
    src => 'tank/ROOT/newchild',
    recursive => 'off',
    synczbe => 'on',
    dst_test => 'backup/ROOT/newchild',
    dst_test_valid => 1,
    dst_test_precmd => 'off',
    dst_test_pstcmd => 'off',
    snapSendFilter => qr/.*/,
    snapCleanFilter => qr/.*/,
    srcPlanHash => {},
    dst_testPlanHash => {},
    tsformat => '%Y-%m-%d',
};

is($ZnapZend::sendRecvCleanup->($znapzend, $backupSet, time), 1,
    'synczbe missing child is handled as a warning');
is_deeply($zfs->{destroyed}, [['tank/ROOT/newchild@old']],
    'synczbe warning does not prevent source snapshot cleanup');
ok((grep { $_ eq 'backup/ROOT/newchild' } @{$zfs->{snapshotQueries}}),
    'destination cleanup is still considered after a synczbe warning');
my $messages = join "\n", @{$log->{messages}};
like($messages, qr/^WARNING: 2 synczbe warning\(s\) for tank\/ROOT\/newchild; these warnings alone do not suspend cleanup:$/m,
    'synczbe omission is listed in a distinct warning summary');
like($messages, qr{tank/ROOT/newchild -> backup/ROOT/newchild:},
    'synczbe warning identifies the affected destination');
like($messages, qr{tank/ROOT/newchild: synczbe is enabled but recursive is not on; child datasets, including boot environments, will not be processed by this backup set\. Enable recursive=on \(locally or through an inherited setting\)\.},
    'synczbe without recursion warns that child boot environments will not be processed');
unlike($messages, qr/ERROR:|send task\(s\) failed/,
    'synczbe omission is not reported as a send error');

$log->{messages} = [];
$backupSet->{recursive} = undef;
$zfs->{effectiveProperties} = [{
    src => 'tank/ROOT/newchild',
    recursive => 'on',
}];
$ZnapZend::sendRecvCleanup->($znapzend, $backupSet, time);
$messages = join "\n", @{$log->{messages}};
unlike($messages, qr/recursive is not on/,
    'inherited recursive=on prevents the child boot environment warning');
is_deeply($zfs->{propertyQueries}->[-1], ['tank/ROOT/newchild', 0, 1],
    'effective recursive setting is checked with inherited properties enabled');

done_testing();

1;
