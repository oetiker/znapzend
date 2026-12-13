package ZnapZend::ZFS;

use Mojo::Base -base;
use Mojo::Exception;
use Mojo::IOLoop::Subprocess;
use Data::Dumper;
use Scalar::Util qw(blessed);
use Text::ParseWords qw(shellwords);
use ZnapZend::InheritLevels;

### attributes ###
has debug           => sub { 0 };
has noaction        => sub { 0 };
has nodestroy       => sub { 1 };
has oracleMode      => sub { 0 };
has recvu           => sub { 0 };
has resume          => sub { 0 };
has compressed      => sub { 0 };
has sendRaw         => sub { 0 };
has skipIntermediates => sub { 0 };
has forbidDestRollback => sub { 0 };
has lowmemRecurse   => sub { 0 };
has zfsGetType      => sub { 0 };
has rootExec        => sub { q{} };
has sendDelay       => sub { 3 };
has connectTimeout  => sub { 30 };
has propertyPrefix  => sub { q{org.znapzend} };
has sshCmdArray     => sub { [qw(ssh),
    qw(-o batchMode=yes -o), 'ConnectTimeout=' . shift->connectTimeout] };
has mbufferParam    => sub { [qw(-q -s 256k -W 600 -m)] }; #don't remove the -m as the buffer size will be added
has scrubInProgress => sub { qr/scrub in progress/ };

has zLog            => sub {
    my $stack = "";
    for (my $i = 0; my @r = caller($i); $i++) { $stack .= "$r[1]:$r[2] $r[3]\n"; }
    Mojo::Exception->throw('ZFS::zLog must be specified at creation time!' . "\n$stack");
};
has priv            => sub { my $self = shift; [$self->rootExec ? split(/ /, $self->rootExec) : ()] };

# Callback, may be populated by ZnapZend.pm making its zZfs field:
has getDstDataSetForSrcDataSet => sub { return undef; };

### private functions ###

# Prefix of the exception message thrown by sendRecvSnapshots() when a
# synczbe=on clone can not be sent yet, because the dataset of its origin
# snapshot is not on the destination yet (e.g. is handled later in this
# round); callers can retry such datasets, see isSynczbeDeferred().
use constant SYNCZBE_DEFERRED_PREFIX => 'DEFERRED(synczbe): ';

# Prefix of the error for a missing destination dataset which synczbe could
# not make by cloning, and which we must not create from scratch because
# autoCreation was not enabled.
use constant SYNCZBE_NOCREATE_PREFIX => 'NOT CREATED(synczbe): ';

my $splitHostDataSet = sub {
    # When troubleshooting, set to 1:
    my $debugHere = 0;
    #my $debugHere = 1;

    # See also https://github.com/oetiker/znapzend/issues/585
    # If there are further bugs in the regex, comment away the
    # next implementation line and fall through to verbosely
    # debugging code below to try and iterate a fix.
    # In the "if" clause below we separate the regular expressions
    # for the use-case where we have two "@" characters:
    #   user@host:dataset@snap
    # from having zero or one "@" characters:
    #   host:dataset
    #   host:dataset@snap
    #   user@host:dataset
    # and note that dataset may lack "/" chars (root dataset
    # of a pool), and (non-root?) dataset and snapshot names
    # may have ":" chars of their own, e.g.
    #   ...@znapzend-auto-2024-01-08T10:22:13Z
    #   pond/export/vm-1:2
    # Also note that we can not discern "X@Y:Z" strings by pattern
    # alone - are they a remote "user@host:rootds" or a local
    # "rootds@funny:snapname"? For practical purposes, we proclaim
    # preference for the former: we are more likely to look at funny
    # local snapshot names, than to back up to (or otherwise care
    # about) remote pools' ROOT datasets.
    my $count = ($_[0] =~ tr/@//);
    if ($count > 1) {
        #return ($_[0] =~ /^(?:([^:\/]+):)?([^@\s]+|[^@\s]+\@[^@\s]+)$/);
        print STDERR "[D] splitHostDataSet: use-case: Two or more \@\n" if $debugHere;
        return ($_[0] =~ /^(?:([^:\/]+):)?([^@\s]+\@[^@\s]+)$/);
    } else {
        # Zero or one "@"
        # Either "[host:]dataset[@snap]" or "[user@]host:dataset"
        print STDERR "[D] splitHostDataSet: use-case: zero or one \@: " if $debugHere;
        if ($_[0] =~ /^[^:@\/]+:/) {
            # Got a colon before any "@" (if at all present):
            # assume    host:... (no "user@")
            print STDERR "colon before any frog\n" if $debugHere;
            return ($_[0] =~ /^(?:([^:@\/]+):)([^@\s]+|[^@\s]+\@[^@\s]+)$/);
        } elsif ($_[0] =~ /^[^:@\/]+\//) {
            # Slashes are not anticipated in user or host names, so:
            # assume    poolroot/...
            print STDERR "slashes before colon\n" if $debugHere;
            return (undef, $_[0]);
        } elsif ($_[0] =~ /^[^:\/@]+@[^:@\/]+$/) {
            # X@Y without colons or slashes:
            # assume    poolroot@snap
            print STDERR "no colon, no slash, with frog\n" if $debugHere;
            return (undef, $_[0]);
        } elsif ($_[0] =~ /^[^:@\/]+@[^:@\/]+:.*\//) {
            # X@Y:Z/W - snapshot names can not have slashes
            # assume    X@Y = user@host, Z/W = rootds/ds...[@snap]
            print STDERR "X\@Y:Z/W without slashes in X and Y\n" if $debugHere;
            return ($_[0] =~ /^([^:\/]+):(.+)$/);
        } elsif ($_[0] =~ /^[^:@\/]+@[^:@\/]+:/) {
            # X@Y:Z without slashes in X and Y - may be:
            # either    user@host:...
            # or e.g.   rootds@snap-12:34:56
            print STDERR "X\@Y:Z without slashes in X and Y\n" if $debugHere;
        }
        print STDERR "other\n" if $debugHere;
        return ($_[0] =~ /^(?:([^:@\/]+):)?([^@\s]+|[^@\s]+\@[^@\s]+)$/);
    }

    my @return;
    ###push @return, ($_[0] =~ /^(?:(.+)\s)?([^\s]+)$/);
    ###push @return, ($_[0] =~ /^(?:([^:\/]+):)?([^:]+|[^:@]+\@.+)$/);
    push @return, ($_[0] =~ /^(?:([^:\/]+):)?([^@\s]+|[^@\s]+\@[^@\s]+)$/);
    # Note: Claims `Use of uninitialized value $return[0]...` when there
    # is no remote host portion matched, so using a map to stringify:
    print STDERR "[D] Split '" . $_[0] . "' into: [" . join(", ", map { defined ? "'$_'" : '<undef>' } @return) . "]\n" if $debugHere;
    return @return;
};

my $splitDataSetSnapshot = sub {
    my $count = ($_[0] =~ tr/@//);
    if ($count > 0) {
        return ($_[0] =~ /^([^\@]+)\@([^\@]+)$/);
    } else {
        return ($_[0], undef);
    }
};

my $shellQuote = sub {
    my @return;

    for my $group (@_){
        my @args = @$group;
        for (@args){
            s/'/'"'"'/g;
        }
        push @return, join ' ', map {/^[-\/@=_0-9a-z]+$/i ? $_ : qq{'$_'}} @args;
    }

    return join '|', @return;
};

### private methods ###
my $buildRemoteRefArray = sub {
    my $self = shift;
    my $remote = shift;

    if ($remote){
        return [@{$self->sshCmdArray}, $remote, $shellQuote->(@_)];
    }

    return @_;
};

my $buildRemote = sub {
    my $self = shift;
    my @list = $self->$buildRemoteRefArray(@_);

    return @{$list[0]};
};

my $scrubZpool = sub {
    my $self = shift;
    my $startstop = shift;
    my $zpool = shift;
    my $remote;

    ($remote, $zpool) = $splitHostDataSet->($zpool);
    my @cmd = (@{$self->priv}, ($startstop ? qw(zpool scrub) : qw(zpool scrub -s)));

    my @ssh = $self->$buildRemote($remote, [@cmd, $zpool]);
    print STDERR '# ' . ($self->noaction ? "WOULD # " : "" ) . join(' ', @ssh) . "\n" if $self->debug;
    system(@ssh) && Mojo::Exception->throw('ERROR: cannot '
        . ($startstop ? 'start' : 'stop') . " scrub on $zpool") if !$self->noaction;

    return 1;
};

# synczbe=on helpers: temporarily disarm the "zoned" property (illumos zone
# roots) of a destination dataset (and its parent) which blocks cloning,
# promotion, renaming and receiving there, then restore it as it was.
# Pending restorations are tracked in this hash so that they can be done
# even if we get interrupted (END block and signal handlers below); keys
# are "remote\0dataset", values are hashes with the details to restore.
my %zonedPending;
my $zonedSignalsHooked = 0;

# Runs a "zfs ..." command (array ref) here or on a remote, honoring noaction
my $runZfsCmd = sub {
    my $self = shift;
    my $remote = shift;
    my $cmd = shift;
    my $errMsg = shift;

    my @ssh = $self->$buildRemote($remote, [@{$self->priv}, 'zfs', @$cmd]);
    print STDERR '# ' . ($self->noaction ? "WOULD # " : "" ) . join(' ', @ssh) . "\n" if $self->debug;
    return 1 if $self->noaction;
    system(@ssh) == 0 or Mojo::Exception->throw($errMsg);
    return 1;
};

# Returns (value, source) of "zoned" property, or an empty list if unknown
my $zonedGet = sub {
    my $self = shift;
    my $remote = shift;
    my $dataSet = shift;

    my @ssh = $self->$buildRemote($remote, [@{$self->priv}, qw(zfs get -H -o), q(value,source), q(zoned), $dataSet]);
    print STDERR '# ' . join(' ', @ssh) . "\n" if $self->debug;
    open my $fh, '-|', @ssh or return ();
    my $line = <$fh>;
    close $fh;
    return () if !defined($line);
    chomp $line;
    my ($value, $source) = split /\s+/, $line, 2;
    return () if !defined($value) || !defined($source);
    # Source may be e.g. "inherited from pool/x"
    $source =~ s/\s.*$//;
    return ($value, $source);
};

my $zonedRearm = sub {
    my $self = shift;

    # Be careful not to be interrupted by user while restoring the state
    local $SIG{INT} = 'IGNORE';

    for my $key (sort keys %zonedPending) {
        my $e = delete $zonedPending{$key};
        my $obj = $e->{self};
        my @cmd;
        if ($e->{source} eq 'local') {
            @cmd = ('set', 'zoned=' . $e->{value}, $e->{dataSet});
        } elsif ($e->{source} eq 'inherited') {
            @cmd = ('inherit', 'zoned', $e->{dataSet});
        } else {
            # Default or otherwise: nothing sensible to restore
            next;
        }
        $obj->zLog->debug("synczbe: restoring 'zoned' property on $e->{dataSet}" . ($e->{remote} ? " on $e->{remote}" : '') . " (was $e->{source} $e->{value})");
        eval { $obj->$runZfsCmd($e->{remote}, \@cmd, "ERROR: cannot restore 'zoned' property on $e->{dataSet}"); 1 }
            or $obj->zLog->warn("WARNING: could not restore 'zoned' property on $e->{dataSet}: $@");
    }
    return 1;
};

# Last-resort restoration if we are interrupted or die with a disarmed dataset
END {
    for my $e (values %zonedPending) {
        $e->{self}->$zonedRearm() if $e->{self};
        last;
    }
}

my $zonedHookSignals = sub {
    return if $zonedSignalsHooked;
    $zonedSignalsHooked = 1;
    for my $sig (qw(INT TERM HUP)) {
        my $old = $SIG{$sig};
        $SIG{$sig} = sub {
            for my $e (values %zonedPending) {
                $e->{self}->$zonedRearm() if $e->{self};
                last;
            }
            if (ref($old) eq 'CODE') {
                $old->(@_);
            } else {
                $SIG{$sig} = 'DEFAULT';
                kill $sig, $$;
            }
        };
    }
};

# Turn "zoned" off for dataset (if on) and remember how to restore it
my $zonedDisarmOne = sub {
    my $self = shift;
    my $remote = shift;
    my $dataSet = shift;

    my ($value, $source) = $self->$zonedGet($remote, $dataSet);
    return 0 if !defined($value) || $value ne 'on';

    $zonedHookSignals->();
    $self->zLog->debug("synczbe: disarming 'zoned' property on $dataSet" . ($remote ? " on $remote" : ''));
    $self->$runZfsCmd($remote, ['set', 'zoned=off', $dataSet], "ERROR: cannot disarm 'zoned' property on $dataSet");
    $zonedPending{($remote // '') . "\0" . $dataSet} = {
        self => $self, remote => $remote, dataSet => $dataSet,
        source => $source, value => $value
    } if !$self->noaction;
    return 1;
};

# Disarm "zoned" for a destination dataset which may or may not exist yet,
# so (re-)creating it is not blocked: the dataset itself if it exists and
# is zoned, and then its parent if that remains in the way. If the dataset
# is yet to be created, we need its parent not zoned.
my $zonedDisarm = sub {
    my $self = shift;
    my $remote = shift;
    my $dataSet = shift;

    my ($parent) = $dataSet =~ /^(.*)\/[^\/]+$/;
    my ($value) = $self->$zonedGet($remote, $dataSet);
    if (defined($value)) {
        # Exists
        return if $value ne 'on';
        $self->$zonedDisarmOne($remote, $parent) if defined($parent);
        # Re-evaluate: maybe changing the parent was enough
        $self->$zonedDisarmOne($remote, $dataSet);
    } else {
        $self->$zonedDisarmOne($remote, $parent) if defined($parent);
    }
    return;
};

# When a dataset is renamed (to a backup), it should not keep an "on" value
# restored by us under its old name: forget it and let it inherit instead.
my $zonedForget = sub {
    my $self = shift;
    my $remote = shift;
    my $dataSet = shift;
    # Returns true if there was something to forget
    return defined(delete $zonedPending{($remote // '') . "\0" . $dataSet});
};

### public methods ###
sub dataSetExists {
    # Note: Despite the "dataset" in the name, this routine only asks about
    # the "live datasets" (filesystem,volume) and not snapshots which are
    # also a type of dataset in ZFS terminology. See snapshotExists() below.
    my $self = shift;
    my $dataSet = shift;
    my $remote;

    #just in case if someone asks to check '';
    return 0 if !$dataSet;

    ($remote, $dataSet) = $splitHostDataSet->($dataSet);
    my @ssh = $self->$buildRemote($remote, [@{$self->priv}, qw(zfs list -H -o name -t), 'filesystem,volume', $dataSet]);

    print STDERR '# ' . join(' ', @ssh) . "\n" if $self->debug;
    open my $dataSets, '-|', @ssh
        or Mojo::Exception->throw('ERROR: cannot get datasets'
            . ($remote ? " on $remote" : ''));

    my @dataSets = <$dataSets>;
    chomp(@dataSets);

    return grep { $dataSet eq $_ } @dataSets;
}

sub getDataSetOrigin {
    # Unlike many other methods nearby, this one returns undef (not 0) in case
    # of either bad request or lack of origin (not set, reported by zfs as '-').
    # Otherwise returns a string (snapshot relevant in that pool, original or
    # backup -- note that they may differ in views on which dataset is 'origin'
    # and which is a clone; `zfs promote` changes that easily).
    my $self = shift;
    my $dataSet = shift;
    my $remote;

    #just in case if someone asks to check '';
    return undef if !$dataSet;

    ($remote, $dataSet) = $splitHostDataSet->($dataSet);
    my @ssh = $self->$buildRemote($remote, [@{$self->priv}, qw(zfs get -H -o value origin), $dataSet]);

    print STDERR '# ' . join(' ', @ssh) . "\n" if $self->debug;
    open my $origin_fh, '-|', @ssh
        or Mojo::Exception->throw('ERROR: cannot get dataset origin'
            . ($remote ? " on $remote" : ''));

    my $origin = <$origin_fh>;
    chomp($origin) if $origin;

    return (defined($origin) && $origin ne '-') ? ($remote ? "$remote:" : '') . $origin : undef;
}

sub listDataSetOrigins {
    # Returns a hash reference of direct children (and the parent itself) of
    # the specified dataset, mapping dataset names (without remote host name)
    # to their origin snapshots, or to undef for datasets which are not clones
    # (e.g. are "history owners" in ZFS Boot Environments, see synczbe).
    my $self = shift;
    my $parent = shift;
    my $remote;
    my %origins;

    return \%origins if !$parent;

    ($remote, $parent) = $splitHostDataSet->($parent);
    my @ssh = $self->$buildRemote($remote, [@{$self->priv}, qw(zfs list -H -d1 -t), 'filesystem,volume', qw(-o), q(name,origin), q(-r), $parent]);

    print STDERR '# ' . join(' ', @ssh) . "\n" if $self->debug;
    open my $fh, '-|', @ssh
        or Mojo::Exception->throw('ERROR: cannot get dataset origins'
            . ($remote ? " on $remote" : ''));

    while (my $line = <$fh>) {
        chomp $line;
        my ($name, $origin) = split /\s+/, $line, 2;
        next if !defined($name) || $name eq '';
        $origins{$name} = (!defined($origin) || $origin eq '' || $origin eq '-') ? undef : $origin;
    }
    close $fh;

    return \%origins;
}

sub getSnapshotGuid {
    # Returns the GUID of a snapshot (optionally prefixed by "host:"), or
    # undef if not known. GUIDs are preserved by zfs send/recv, so they
    # identify "the same" snapshot on source and destination regardless of
    # dataset names, which change with `zfs rename` and `zfs promote`
    # (snapshots move to the dataset which owns the history).
    my $self = shift;
    my $snapshot = shift;
    my $remote;

    return undef if !$snapshot;

    ($remote, $snapshot) = $splitHostDataSet->($snapshot);
    my @ssh = $self->$buildRemote($remote, [@{$self->priv}, qw(zfs get -H -o value guid), $snapshot]);

    print STDERR '# ' . join(' ', @ssh) . "\n" if $self->debug;
    open my $fh, '-|', @ssh
        or return undef;
    my $guid = <$fh>;
    close $fh;
    chomp($guid) if defined $guid;

    return (defined($guid) && $guid =~ /^\S+$/ && $guid ne '-') ? $guid : undef;
}

sub listSnapshotGuids {
    # Returns an array reference of [ snapshot name, guid ] pairs for
    # snapshots of the dataset (optionally prefixed by "host:"; names are
    # returned without the host), oldest first. If $recursive is set, also
    # snapshots of all descendants are listed. Returns an empty list if
    # the request fails.
    my $self = shift;
    my $dataSet = shift;
    my $recursive = shift;
    my $remote;
    my @result;

    return \@result if !$dataSet;

    ($remote, $dataSet) = $splitHostDataSet->($dataSet);
    my @ssh = $self->$buildRemote($remote, [@{$self->priv}, qw(zfs list -H -t snapshot -o), 'name,guid', qw(-s createtxg),
        ($recursive ? '-r' : ('-d', '1')), $dataSet]);

    print STDERR '# ' . join(' ', @ssh) . "\n" if $self->debug;
    open my $fh, '-|', @ssh
        or return \@result;
    while (my $line = <$fh>) {
        chomp $line;
        my ($name, $guid) = split /\s+/, $line, 2;
        next if !defined($name) || !defined($guid) || $name !~ /\@/;
        push @result, [$name, $guid];
    }
    close $fh;

    return \@result;
}

sub isSynczbeNotCreated {
    my $self = shift;
    my $err = shift;
    my $msg = (blessed $err && $err->can('message')) ? $err->message : "$err";
    return (index($msg, SYNCZBE_NOCREATE_PREFIX) == 0) ? 1 : 0;
}

sub isSynczbeDeferred {
    # Is the error (string or exception object) a request to retry this
    # dataset later, once its origin dataset got replicated (synczbe=on)?
    my $self = shift;
    my $err = shift;
    return 0 if !defined($err);
    my $msg = (blessed($err) && $err->can('message')) ? $err->message : "$err";
    return (index($msg, SYNCZBE_DEFERRED_PREFIX) == 0) ? 1 : 0;
}

sub sortDataSetsOriginsFirst {
    # Takes an array reference of (local) dataset names, and returns a new
    # array reference with the same names in an order such that a dataset
    # which is a clone comes after the dataset it was cloned from, if both
    # are in the list: "history owners" go first, so that clones can then
    # be created on destination from origin snapshots already replicated
    # (see synczbe). Otherwise the original order is preserved, as it is
    # for datasets caught in a loop (should not happen).
    my $self = shift;
    my $list = shift;

    my %origin; # dataset => dataset which it is cloned from
    for my $ds (@$list) {
        my $o = $self->getDataSetOrigin($ds);
        next if !$o;
        $o =~ s/@.*$//;
        $origin{$ds} = $o if $o ne $ds;
    }

    my %pending = map { $_ => 1 } @$list;
    my @sorted;
    my $progress = 1;
    while (scalar(%pending) && $progress) {
        $progress = 0;
        for my $ds (@$list) {
            next if !$pending{$ds};
            next if exists($origin{$ds}) && $pending{$origin{$ds}};
            push @sorted, $ds;
            delete $pending{$ds};
            $progress = 1;
        }
    }

    # Whatever remains (loops): keep original order
    for my $ds (@$list) {
        push @sorted, $ds if $pending{$ds};
    }

    return \@sorted;
}

sub snapshotExists {
    my $self = shift;
    # Note: this is a fully qualified name of dataset@snapshot ZFS object,
    # not just the snapname. May also be with remote destination ID.
    my $snapshot = shift;
    my $quiet = shift; # Maybe we expect it to not be there?
    if (!defined($quiet)) { $quiet = 0; }
    my $quietStr = ( $quiet ? '2>/dev/null' : '');

    my $remote;

    #just in case if someone asks to check '';
    return 0 if !$snapshot;

    ($remote, $snapshot) = $splitHostDataSet->($snapshot);
    my @ssh = $self->$buildRemote($remote,
        [@{$self->priv}, qw(zfs list -H -o name -t snapshot), $snapshot]);

    print STDERR '# ' . join(' ', @ssh, $quietStr) . "\n" if $self->debug;
    # FIXME : Find a way to really use $quietStr here safely... backticks?
    open my $snapshots, '-|', @ssh
        or Mojo::Exception->throw('ERROR: cannot get snapshots'
            . ($remote ? " on $remote" : ''));

    my @snapshots = <$snapshots>;
    chomp(@snapshots);

    return grep { $snapshot eq $_ } @snapshots;
}

sub listDataSets {
    # Note: Despite the "dataset" in the name, this routine only asks about
    # the "live datasets" (filesystem,volume) and not snapshots which are
    # also a type of dataset in ZFS terminology. See listSnapshots() below.
    my $self = shift;
    my $remote = shift;
    my $rootDataSets = shift; # May be not passed, or may be a string, or an array of strings
    my $recurse = shift; # May be not passed => undef

    my @ssh = $self->$buildRemote($remote, [@{$self->priv}, qw(zfs list -H -o name -t), 'filesystem,volume']);
    # By default this lists all fs/vol datasets in the system
    # Optionally we can ask for specific rootDataSets possibly with children
    if (defined ($rootDataSets) && $rootDataSets) {
        my @useRDS;
        if ( (ref($rootDataSets) eq 'ARRAY') ) {
            if (scalar(@$rootDataSets) > 0) {
                push (@useRDS, @$rootDataSets);
            }
        } else {
            # Assume string
            if ($rootDataSets ne "") {
                push (@useRDS, ($rootDataSets));
            }
        }
        if (scalar(@useRDS) > 0) {
            if (defined ($recurse) && $recurse) {
                push (@ssh, qw(-r));
            }
            push(@ssh, @useRDS);
        }
    }

    print STDERR '# ' . join(' ', @ssh) . "\n" if $self->debug;
    open my $dataSets, '-|', @ssh
        or Mojo::Exception->throw('ERROR: cannot get datasets'
            . ($remote ? " on $remote" : ''));

    my @dataSets = <$dataSets>;
    chomp(@dataSets);

    return \@dataSets;
}

sub listSnapshots {
    my $self = shift;
    my $dataSet = shift;
    my $snapshotFilter = shift // qr/.*/;
    my $lastSnapshotToSee = shift // undef; # Stop creation-ordered listing after registering this snapshot name - if there is one in the filtered selection
    if (defined($lastSnapshotToSee)) {
        if ($lastSnapshotToSee eq "") { $lastSnapshotToSee = undef; }
        else { $lastSnapshotToSee =~ s/^.*\@// ; }
    }
    my $remote;
    my @snapshots;

    ($remote, $dataSet) = $splitHostDataSet->($dataSet);
    my @ssh = $self->$buildRemote($remote,
        [@{$self->priv}, qw(zfs list -H -o name -t snapshot -s creation -d 1), $dataSet]);

    print STDERR '# ' . join(' ', @ssh) . "\n" if $self->debug;
    open my $snapshots, '-|', @ssh
        or Mojo::Exception->throw("ERROR: cannot get snapshots on $dataSet");

    while (my $snap = <$snapshots>){
        chomp $snap;
        if (defined($lastSnapshotToSee)) {
            if ($snap  =~ /^\Q$dataSet\E\@$lastSnapshotToSee$/) {
                # Only add this name to list if it matches $snapshotFilter ...
                push @snapshots, $snap if $snap =~ /^\Q$dataSet\E\@$snapshotFilter$/;
                # ...but still stop iterating
                $self->zLog->debug("listSnapshots() : for dataSet='$dataSet' snapshotFilter='$snapshotFilter' lastSnapshotToSee='$lastSnapshotToSee' matched '$snap' and stopping the iteration");
                last;
            }
        }
        next if $snap !~ /^\Q$dataSet\E\@$snapshotFilter$/;
        push @snapshots, $snap;
    }

    @snapshots = map { ($remote ? "$remote:" : '') . $_ } @snapshots;
    return \@snapshots;
}

sub extractSnapshotNames {
    # Routines like listSnapshots() operate with fully qualified
    # "dataset@snapname" strings as returned by ZFS. For some data
    # matching we need to compare just the "snapname" lists.
    my $self = shift;
    my $array = shift; # Note: call with extractSnapshotNames(\@arrVarName) !
    my @ret;
    if (ref($array) eq 'ARRAY') {
        if (scalar(@$array)) {
            for (@$array) {
                /\@(.+)$/ and push @ret, $1;
            }
        }
    } else {
#        return \@ret if (!$array);
#        eval { return \@ret if ($array == 1); };

        # String or unprocessed whitespace separated series?
        #print STDERR "=== extractSnapshotNames:\n\tGOT '" . ref($array) . "', will recurse: " . Dumper($array) if $self->debug;
        if ($array =~ m/\s+/) {
            my @tmp = split(/\s+/, $array);
            #print STDERR "=== extractSnapshotNames:\n\tTMP: " . Dumper(\@tmp) if $self->debug;
            return $self->extractSnapshotNames(\@tmp);
        }
        return $self->extractSnapshotNames( [$array] );
    }
    #print STDERR "=== extractSnapshotNames:\n\tGOT '" . ref($array) . "': " . Dumper($array) . "\tMADE: " . Dumper(\@ret) if $self->debug;
    return \@ret;
}

### Works:
# $self->zZfs->extractSnapshotNames( [ 'dsa@test1', 'dsa@test2', 'dsa@test3' ] );
# $self->zZfs->extractSnapshotNames('ds@test1 ds@test2
#   ds@test3');

### Does not work;
# $self->zZfs->extractSnapshotNames( qw(dsq@test1 dsq@test2 dsq@test3) );



sub createDataSet {
    my $self = shift;
    my $dataSet = shift;
    my $remote;

    #just in case if someone asks to check '';
    return 0 if !$dataSet;

    ($remote, $dataSet) = $splitHostDataSet->($dataSet);
    my @ssh = $self->$buildRemote($remote,
        [@{$self->priv}, qw(zfs create -p), $dataSet]);

    print STDERR '# ' . ($self->noaction ? "WOULD # " : "" ) . join(' ', @ssh) . "\n" if $self->debug;

    #return if 'noaction' or dataset creation successful
    return 1 if $self->noaction || !system(@ssh);

    #check if dataset already exists and therefore creation failed
    return 0 if $self->dataSetExists($dataSet);

    #creation failed and dataset does not exist, throw an exception
    Mojo::Exception->throw("ERROR: cannot create dataSet $dataSet");
}

sub listSubDataSets {
    my $self = shift;
    my $hostAndDataSet = shift;
    my @dataSets;

    my ($remote, $dataSet) = $splitHostDataSet->($hostAndDataSet);
    my @ssh = $self->$buildRemote($remote, [@{$self->priv}, qw(zfs list -H -r -o name -t), 'filesystem,volume', $dataSet]);

    print STDERR '# ' . join(' ', @ssh) . "\n" if $self->debug;
    open my $dataSets, '-|', @ssh
        or Mojo::Exception->throw("ERROR: cannot get sub datasets on $dataSet");

    while (my $task = <$dataSets>){
        chomp $task;
        next if $task !~ /^\Q$dataSet\E/;
        push @dataSets, $task;
    }

    my @subDataSets = map { ($remote ? "$remote:" : '') . $_ } @dataSets;

    return \@subDataSets;
}

sub createSnapshot {
    my $self = shift;
    my $hostAndDataSet = shift;
    my @recursive = $_[0] ? ('-r') : ();


    my ($remote, $dataSet) = $splitHostDataSet->($hostAndDataSet);
    my @ssh = $self->$buildRemote($remote, [@{$self->priv}, qw(zfs snapshot), @recursive, $dataSet]);

    print STDERR '# ' . ($self->noaction ? "WOULD # " : "" ) .  join(' ', @ssh) . "\n" if $self->debug;

    #return if 'noaction' or snapshot creation successful
    return 1 if $self->noaction || !system(@ssh);

    #check if snapshot already exists and therefore creation failed
    return 0 if $self->snapshotExists($dataSet);

    #creation failed and snapshot does not exist, throw an exception
    Mojo::Exception->throw("ERROR: cannot create snapshot $dataSet");
}

sub destroySnapshots {
    # known limitation: snapshots from subdatasets have to be
    # destroyed individually on some ZFS implementations
    my $self = shift;
    my @toDestroy = ref($_[0]) eq "ARRAY" ? @{$_[0]} : ($_[0]);
    my %toDestroy;
    my ($remote, $dataSet, $snapshot);
    my @recursive = $_[1] ? ('-r') : ();

    #oracleMode: destroy each snapshot individually
    if ($self->oracleMode){
        my $destroyError = '';
        for my $task (@toDestroy){
            my ($remote, $dataSetPathAndSnap) = $splitHostDataSet->($task);
            my ($dataSet, $snapshot) = $splitDataSetSnapshot->($dataSetPathAndSnap);
            if (defined ($dataSet)) {
                my @ssh = $self->$buildRemote($remote, [@{$self->priv}, qw(zfs destroy), @recursive, "$dataSet\@$snapshot"]);

                print STDERR '# ' . (($self->noaction || $self->nodestroy) ? "WOULD # " : "") . join(' ', @ssh) . "\n" if $self->debug;
                system(@ssh) and $destroyError .= "ERROR: cannot destroy snapshot $dataSet\@$snapshot\n"
                    if !($self->noaction || $self->nodestroy);
            } else {
                print STDERR "[D] task='$task' => remote='$remote' dataSetPathAndSnap='$dataSetPathAndSnap' => dataSet='$dataSet' snapshot='$snapshot'\n";
                Mojo::Exception->throw("ERROR: oracleMode destroy: failed to parse task='$task', got undefined dataSet and/or snapshot");
            }
        }
        #remove trailing \n
        chomp $destroyError;
        Mojo::Exception->throw($destroyError) if $destroyError ne '';

        return 1;
    }

    #combinedDestroy
    #collect "dataset1@snap1,snap2 dataset2@snap1,snap2,snap3..."
    #to destroy one dataset at a time (maybe many snaps per each)
    for my $task (@toDestroy){
        my ($remote, $dataSetPathAndSnap) = $splitHostDataSet->($task);
        my ($dataSet, $snapshot) = $splitDataSetSnapshot->($dataSetPathAndSnap);
        if (defined ($dataSet)) {
            #tag local snapshots as 'local' so we have a key to build the hash
            $remote = $remote || 'local';
            exists $toDestroy{$remote} or $toDestroy{$remote} = {};
            exists $toDestroy{$remote}{$dataSet} or $toDestroy{$remote}{$dataSet} = [];
            push @{$toDestroy{$remote}{$dataSet}}, scalar @{$toDestroy{$remote}{$dataSet}} ? $snapshot : "$dataSet\@$snapshot" ;
        } else {
            print STDERR "[D] task='$task' => remote='$remote' dataSetPathAndSnap='$dataSetPathAndSnap' => dataSet='$dataSet' snapshot='$snapshot'\n";
            Mojo::Exception->throw("ERROR: combinedDestroy: failed to parse task='$task', got undefined dataSet and/or snapshot");
        }
    }

    for $remote (keys %toDestroy){
        for $dataSet (keys %{$toDestroy{$remote}}){
            #check if remote is flagged as 'local'.
            my @ssh = $self->$buildRemote($remote ne 'local'
                ? $remote : undef, [@{$self->priv}, qw(zfs destroy), @recursive, join(',', @{$toDestroy{$remote}{$dataSet}})]);

            print STDERR '# ' . (($self->noaction || $self->nodestroy) ? "WOULD # " : "")  . join(' ', @ssh) . "\n" if $self->debug;
            system(@ssh) && Mojo::Exception->throw("ERROR: cannot destroy snapshot(s) $toDestroy[0]")
                if !($self->noaction || $self->nodestroy);
        }
    }

    return 1;
}

sub lastAndCommonSnapshots {
    my $self = shift;
    my $srcDataSet = shift;
    my $dstDataSet = shift;
    my $snapshotFilter = shift // qr/.*/;
    my $lastSnapshotToSee = shift // undef; # Stop creation-ordered listing after registering this snapshot name - if there is one in the filtered selection
    if (defined($lastSnapshotToSee)) {
        if ($lastSnapshotToSee eq "") { $lastSnapshotToSee = undef; }
        else { $lastSnapshotToSee =~ s/^.*\@// ; }
    }

    my $srcSnapshots = $self->listSnapshots($srcDataSet, $snapshotFilter, $lastSnapshotToSee);
    my $dstSnapshots = $self->listSnapshots($dstDataSet, $snapshotFilter, $lastSnapshotToSee);

    return (undef, undef, undef) if !scalar @$srcSnapshots;

    # For default operations, snapshot name is the time-based pattern
    my ($i, $snapName);
    for ($i = $#{$srcSnapshots}; $i >= 0; $i--){
        ($snapName) = ${$srcSnapshots}[$i] =~ /^\Q$srcDataSet\E\@($snapshotFilter)/;

        last if grep { /\@$snapName$/ } @$dstSnapshots;
    }

    ### print STDERR "LASTCOMMON: i=$i snapName=$snapName\nSRC: " . Dumper($srcSnapshots) . "DST: ". Dumper($dstSnapshots) . "LastToSee: " . Dumper($lastSnapshotToSee) if $self->debug;
    # returns: ($lastSrcSnapshotName, $lastCommonSnapshotName, $dstSnapCount)
    return (
        ${$srcSnapshots}[-1],
        ( ($i >= 0 && grep { /\@$snapName$/ } @$dstSnapshots) ? ${$srcSnapshots}[$i] : undef),
        scalar @$dstSnapshots
        );
}

sub mostRecentCommonSnapshot {
    # This is similar to lastAndCommonSnapshots() above, but considers not only
    # the "live" information from a currently accessible destination, but as a
    # fallback also the saved last-known-synced snapshot name.
    my $self = shift;
    my $srcDataSet = shift;
    my $dstDataSet = shift;
    my $dstName = shift; # name of the znapzend policy => property prefix
    my $snapshotFilter = shift;
    if (!defined($snapshotFilter) || !$snapshotFilter) {
        $snapshotFilter = qr/.*/;
    }

    # We can recurse from sendRecvCleanup() when looking for protected children
    # while preparing for a recursive cleanup of root backed-up source dataset.
    # NOTE that it is then up to zfs command to either return only data for the
    # snapshot named in the argument, or also same-named snapshots in children
    # of the dataset this is a snapshot of, so this flag may be effectively
    # ignored by OS.
    my $recurse = shift; # May be not passed => undef
    if (!defined($recurse)) {
        $recurse = 0;
    }

    # We do not have callers for the "inherit" argument at this time.
    # However we can have users replicating partial trees inheriting a policy.
    # Current call stack for sendRecvCleanup (primary user of this routine)
    # does not provide info whether this mode is used, so to be safer about
    # deletion of "protected" last-known-synced snapshots, we consider both
    # local and inherited values of the dst_X_synced flag, if present.
    # See definition of recognized $inherit values for this context in
    # getSnapshotProperties() code and struct ZnapZend::InheritLevels.
    my $inherit = shift; # May be not passed => undef
    if (!defined($inherit)) {
        # We leave defined but invalid values of $inherit to
        # getSnapshotProperties() to figure out and complain,
        # but for this routine's purposes set a specific default.
        $inherit = ZnapZend::InheritLevels->new;
        $inherit->zfs_local(1);
        $inherit->zfs_inherit(1);
        $inherit->snapshot_recurse_parent(1);
    }

    my ($lastSnapshot, $lastCommonSnapshot, $dstSnapCount);
    ### DEBUG: Uncomment next line to enforce going through getSnapshotProperties() below
    #if(0)
    {
        local $@;
        eval {
            local $SIG{__DIE__};
            ($lastSnapshot, $lastCommonSnapshot, $dstSnapCount) = ($self->lastAndCommonSnapshots($srcDataSet, $dstDataSet, $snapshotFilter))[1];
        };
        if ($@){
            if (blessed $@ && $@->isa('Mojo::Exception')){
                $self->zLog->warn($@->message);
            }
            else{
                $self->zLog->warn($@);
            }
        }
    }

    if (not $lastCommonSnapshot){
        my $dstSyncedPropname = $dstName . '_synced';
        my @dstSyncedProps = [$dstSyncedPropname, $dstName];
        my $srcSnapshots = $self->listSnapshots($srcDataSet, $snapshotFilter);
        my $i;
        # Go from newest snapshot down in history and find the first one
        # to have a "non-false" value (e.g. "1") in its $dstName . '_synced'
        for ($i = $#{$srcSnapshots}; $i >= 0; $i--){
            my $snapshot = ${$srcSnapshots}[$i];
            my $properties = $self->getSnapshotProperties($snapshot, $recurse, $inherit, @dstSyncedProps);
            if ($properties->{$dstName} and ($properties->{$dstName} eq $dstDataSet) and $properties->{$dstSyncedPropname}){
                $lastCommonSnapshot = $snapshot;
                last;
            }
        }
    }
    return $lastCommonSnapshot;
}


sub sendRecvSnapshots {
    my $self = shift;
    my $srcDataSet = shift;
    my $dstDataSet = shift;
    my $dstName = shift; # name of the znapzend policy => property prefix
    my $srcMbuffer = shift // 'off';
    my $srcMbufferSize = shift // '1G'; # documented default for mbuffer_size
    my $dstMbuffer = shift // 'off';
    my $dstMbufferSize = shift // '1G';
    my $snapFilter = shift // qr/.*/;

    # Limit creation-ordered listing after registering this snapshot name,
    # (there may exist newer snapshots that would be not seen and replicated).
    # For practical purposes, this can be used with --since=X mode to ensure
    # that "X" exists on destination if it does not yet (note that if there
    # are newer snapshots on destination, they would be removed to allow
    # receiving "X", unless --forbidDestRollback is requested, in this case).
    my $lastSnapshotToSee = shift // undef; # Stop creation-ordered listing after registering this snapshot name - if there is one in the filtered selection
    if (defined($lastSnapshotToSee)) {
        if ($lastSnapshotToSee eq "") { $lastSnapshotToSee = undef; }
        else { $lastSnapshotToSee =~ s/^.*\@// ; }
    }

    # In certain cases, callers can set this argument to explicitly
    # forbid (0), allow (1) or enforce if needed (2) a rollback of dest.
    my $allowDestRollback = shift // undef;
    if (!defined($allowDestRollback)) { $allowDestRollback = (!$self->sendRaw && !$self->forbidDestRollback) ; }

    # Synchronize automated branching and promotion of ZFS Boot Environments?
    my $synczbe = shift // 'off';

    # Extra mbuffer arguments (e.g. '-R 10M' to rate-limit), configured per
    # backup set via the 'src_mbuffer_param' / 'dst_<key>_mbuffer_param'
    # properties (each inheriting from the general 'mbuffer_param'). They are
    # appended after the built-in mbuffer parameters and the buffer size, on the
    # sending and receiving side respectively. For options mbuffer accepts once
    # (e.g. -R, -W, -s) the last occurrence wins, so a user value overrides the
    # corresponding default.
    my $srcMbufferParam = shift // '';
    my $dstMbufferParam = shift // '';
    my @srcMbufferParamExtra = $srcMbufferParam ne '' ? shellwords($srcMbufferParam) : ();
    my @dstMbufferParamExtra = $dstMbufferParam ne '' ? shellwords($dstMbufferParam) : ();

    # Is creation of missing destination datasets from scratch allowed?
    # With synczbe=on a missing destination may still be made by cloning
    # an equivalent of the source origin, but a full send of a dataset
    # with no relation to anything on destination needs autoCreation.
    # In practice for calls from delivered tools, the value is defaulted
    # as 0 (off) and overridden by CLI flags `--(no)autoCreation` and
    # if they are not passed -- by `dst_N_autocreation` property. Calls
    # from `znapzend` tools pass it explicitly from those resolved values.
    # Tests might however omit the shifted argument, so use the fallback
    # with the old behavior of full send in this method (before the changes
    # for synczbe which added consideration for this at all, previously it
    # was handled by caller and sendRecvSnapshots() always sent if called).
    my $autoCreation = shift // 1;

    my @recvOpt = $self->recvu ? qw(-u) : ();
    push @recvOpt, '-F' if $allowDestRollback;

    # It is really important to NOT skipIntermediates on such dataset trees
    # (naming patterns from OS life-cycle tools or manual intervention likely
    # differ from znapzend patterns, not in the least to be safe from cleanup)!
    my $incrOpt = ($synczbe ne 'on' && $self->skipIntermediates) ? '-i' : '-I';

    my @sendOpt = $self->compressed ? qw(-Lce) : ();
    push @sendOpt, '-w' if $self->sendRaw;
    push @recvOpt, '-s' if $self->resume;
    my $remote;
    my $dstMbufferPort;

    my $dstDataSetPath;
    ($remote, $dstDataSetPath) = $splitHostDataSet->($dstDataSet);

    # As seen through filter:
    # * Last existing snapshot on source,
    # * Last common snapshot between source and this destination,
    # * Overall count of snapshots on destination.
    my ($lastSnapshot, $lastCommon, $dstSnapCount)
        = $self->lastAndCommonSnapshots($srcDataSet, $dstDataSet, $snapFilter, $lastSnapshotToSee);

    if (defined($lastSnapshotToSee)) {
        $self->zLog->debug("sendRecvSnapshots() : " .
            "for srcDataSet='$srcDataSet' srcDataSet='$srcDataSet' " .
            "snapFilter='$snapFilter' lastSnapshotToSee='$lastSnapshotToSee' ".
            "GOT: lastSnapshot='$lastSnapshot' " .
            "lastCommon=" . ($lastCommon ? "'$lastCommon'" : "undef") . " " .
            "dstSnapCount='$dstSnapCount'"
            );
    }

    # We would set these source snapshot properties to mark that
    # this snapshot has been delivered to destination, to keep the
    # newest such snapshot if destination is unreachable currently.
    my %snapshotSynced = (
        $dstName,               $dstDataSet,
        $dstName . '_synced',   1
        );

    # synczbe=on: run a code block (which creates, renames, clones, promotes
    # or receives a destination dataset) with "zoned" property of that
    # destination (and its parent) disarmed, then restore it as it was
    # (even if the block fails or we are interrupted).
    my $zoned = sub {
        my $code = shift;
        return $code->() if $synczbe ne 'on';

        $self->$zonedDisarm($remote, $dstDataSetPath);
        my @res;
        my $ok = eval { @res = $code->(); 1 };
        my $err = $@;
        $self->$zonedRearm();
        die $err if !$ok;
        return @res;
    };

    # If a destination was moved away to be rebased as a clone (see below),
    # but we failed to deliver the replacement, put the old one back (if there
    # is no new dataset made in the meanwhile).
    my $rebasedBackup;
    my $recvOrigin;
    my $rollbackRebase = sub {
        return if !$rebasedBackup || $self->noaction;
        return if $self->dataSetExists($dstDataSet);
        $self->zLog->warn("sendRecvSnapshots(): synczbe=on: failed to rebase $dstDataSetPath, restoring it from $rebasedBackup");
        eval {
            $zoned->(sub {
                $self->$runZfsCmd($remote, ['rename', $rebasedBackup, $dstDataSetPath],
                    "ERROR: cannot rename $rebasedBackup back to $dstDataSetPath");
            });
            1;
        } or $self->zLog->warn("WARNING: could not restore $dstDataSetPath from $rebasedBackup: $@");
        undef $rebasedBackup;
    };

    # synczbe=on: find a snapshot on the destination which is equivalent to
    # the origin snapshot of a source clone (the full name of which is passed
    # as argument, e.g. "pool/ROOT/zbe-60@snap"), so that a destination clone
    # can be made from it, or the source increment can be based on it.
    # Returns the snapshot name on the destination, or undef.
    my $findDstOriginSnap = sub {
        my $srcOrigin = shift;

        my $snapName = $srcOrigin;
        $snapName =~ s/^.*\@//;
        my $originDs = $srcOrigin;
        $originDs =~ s/\@.*$//;

        # The 'origin' property contains the full path on the *source*.
        # If we are replicating src/A to dst/B, and src/A has origin src/P@s,
        # in the simplest case we can expect dst/P@s to exist if we want to
        # use it as an incremental base. But ZnapZend does not just know
        # where the parent was replicated to, so try several likely places.
        my @candidates;

        # 1. Via getDstDataSetForSrcDataSet callback (configured backup sets)
        if (my $cb = $self->getDstDataSetForSrcDataSet) {
            my $mapped = eval { $cb->($originDs, $dstName) };
            push @candidates, $mapped . '@' . $snapName if $mapped;
        }

        # 2. Sibling under the destination parent path
        my ($dstParent) = $dstDataSetPath =~ /^(.*)\/[^\/]+$/;
        my ($originBase) = $originDs =~ /([^\/]+)$/;
        if (defined $dstParent && defined $originBase) {
            push @candidates, ($remote ? "$remote:" : "") . $dstParent . '/' . $originBase . '@' . $snapName;
        }

        # 3. Same snapshot name on the destination dataset, or same full name
        push @candidates, $dstDataSet . '@' . $snapName;
        # (only meaningful for a remote: for a local destination this name
        # is the source's own origin snapshot, not a copy on destination)
        push @candidates, "$remote:" . $srcOrigin if $remote;

        # Names are only hints: a candidate is accepted if its GUID matches
        # that of the source origin snapshot (GUIDs survive send/recv, while
        # dataset names change with rename/promote and may be reused by
        # unrelated families of datasets with same-named snapshots).
        # If GUID of the source snapshot is not known, trust the names.
        my $srcGuid = $self->getSnapshotGuid($srcOrigin);
        for my $cand (@candidates) {
            next if !$self->snapshotExists($cand);
            if (defined $srcGuid) {
                my $g = $self->getSnapshotGuid($cand);
                next if defined($g) && $g ne $srcGuid;
            }
            return $cand;
        }

        # No named candidate matched: the snapshot may have moved to another
        # dataset (e.g. promotion on destination), so look for its GUID in
        # the destination subtrees, from the parent of this dataset upwards
        # (but not as far as the pool root, and for at most 3 levels).
        if (defined $srcGuid && defined $dstParent) {
            my ($srcOriginRemote, $srcOriginPath) = $splitHostDataSet->($srcOrigin);
            my $root = $dstParent;
            for (my $level = 0; $level < 3 && defined $root && $root =~ /\//; $level++) {
                for my $pair (@{$self->listSnapshotGuids(($remote ? "$remote:" : '') . $root, 1)}) {
                    next if $pair->[1] ne $srcGuid;
                    # (a local destination in the same pool as the source
                    # could see the source origin itself)
                    next if !$remote && $pair->[0] eq $srcOriginPath;
                    $self->zLog->debug("sendRecvSnapshots(): synczbe=on: found $srcOrigin on destination as $pair->[0] by GUID $srcGuid");
                    return ($remote ? "$remote:" : '') . $pair->[0];
                }
                ($root) = $root =~ /^(.*)\/[^\/]+$/;
            }
        }
        return undef;
    };

    # synczbe=on: a source dataset which was cloned (e.g. a fresh Boot
    # Environment) and has no snapshots yet has nothing for us to send.
    # Make one, so ZFS can create (or update) the clone on destination
    # from the origin snapshot with it as the increment. Note that name of
    # this snapshot does not match znapzend naming patterns, so it is not
    # cleaned up by retention policies.
    if (!$lastSnapshot && $synczbe eq 'on' && $self->getDataSetOrigin($srcDataSet)) {
        my @t = gmtime();
        my $seedName = sprintf('znapzend-synczbe-%04d-%02d-%02dT%02d:%02d:%02dZ',
            $t[5] + 1900, $t[4] + 1, $t[3], $t[2], $t[1], $t[0]);
        $self->zLog->debug("sendRecvSnapshots(): synczbe=on: $srcDataSet is a clone without snapshots, creating $srcDataSet\@$seedName to send");
        $self->createSnapshot($srcDataSet . '@' . $seedName);
        $lastSnapshot = $srcDataSet . '@' . $seedName;
        # Nothing of this is on destination yet
        $lastCommon = undef;
    }

    # Nothing to do if no snapshot exists on source, or if the last
    # common snapshot is already the last snapshot on source:
    return 1 if !$lastSnapshot;
    if (defined $lastCommon && ($lastSnapshot eq $lastCommon)){
        $self->setSnapshotProperties($lastCommon, \%snapshotSynced);
        return 1;
    }

    # If snapshots do exist on destination, check whether there is
    # no *common* snapshot, as this will cause zfs send/recv to fail:
    #
    # Phase 2 of contrib/synczbe: an existing destination dataset which is
    # standalone (was made by an earlier backup, with its own history) while
    # the source is a clone of some origin snapshot which is available on the
    # destination, should be "rebased" to also be a clone of that origin.
    # To do so, move the old one away to a ".bak" dataset (it is not removed:
    # that is up to the admin) and let a new clone be made and updated below,
    # same as if there was no such destination before.
    if ($synczbe eq 'on' && $self->dataSetExists($dstDataSet)) {
        my $srcOrigin = $self->getDataSetOrigin($srcDataSet);
        if ($srcOrigin && !$self->getDataSetOrigin($dstDataSet) && $self->snapshotExists($srcOrigin)) {
            my $dstOriginSnap = $findDstOriginSnap->($srcOrigin);
            my ($dstOriginRemote, $dstOriginPath) = $dstOriginSnap ? $splitHostDataSet->($dstOriginSnap) : (undef, '');
            $dstOriginPath =~ s/\@.*$//;
            if ($dstOriginSnap && $dstOriginPath ne $dstDataSetPath) {
                $rebasedBackup = $dstDataSetPath . '.bak';
                # Do not clobber an earlier backup
                $rebasedBackup .= '.' . time() if $self->dataSetExists(($remote ? "$remote:" : '') . $rebasedBackup);
                $self->zLog->debug("sendRecvSnapshots(): synczbe=on: rebasing standalone destination $dstDataSetPath as clone of $dstOriginSnap: moving it to $rebasedBackup");
                $zoned->(sub {
                    $self->$runZfsCmd($remote, ['rename', $dstDataSetPath, $rebasedBackup],
                        "ERROR: cannot rename $dstDataSetPath to $rebasedBackup");
                    # A backup copy should not keep a custom "zoned" value
                    # (it eventually stabilizes as "off" to avoid mounting)
                    $self->$zonedForget($remote, $dstDataSetPath);
                    $self->$runZfsCmd($remote, ['inherit', 'zoned', $rebasedBackup],
                        "ERROR: cannot inherit 'zoned' on $rebasedBackup");
                });
                $lastCommon = $srcOrigin;
                $dstSnapCount = 0;
            }
        }
    }

    if (!$lastCommon && $synczbe eq 'on') {
        # Note: if $origin is defined, this is a dataset on the
        # same (non-remote?) source pool as our source dataset:
        my $srcDataSet_origin = $self->getDataSetOrigin($srcDataSet);
        if ($srcDataSet_origin && $self->snapshotExists($srcDataSet_origin)) {
            $self->zLog->debug("sendRecvSnapshots(): synczbe=on: found origin $srcDataSet_origin on source for $srcDataSet");

            # Check if origin (dataset@snap) exists on destination too?
            my $dst_origin_snap = $findDstOriginSnap->($srcDataSet_origin);

            if ($dst_origin_snap) {
                $self->zLog->debug("sendRecvSnapshots(): synczbe=on: found origin snapshot $dst_origin_snap on destination");
                $lastCommon = $srcDataSet_origin;

                # A clone created by clone+promote to restore the source tree
                # has no snapshots of its own yet. zfs recv cannot write the
                # first stream into that pre-created clone, so preserve it
                # and let an origin-aware receive create its replacement.
                my $dstOrigin = $self->getDataSetOrigin($dstDataSet);
                if ($dstOrigin && $dstOrigin ne '-'
                    && !@{$self->listSnapshots($dstDataSet, qr/.*/, undef)}) {
                    $rebasedBackup = $dstDataSetPath . '.bak';
                    $rebasedBackup .= '.' . time()
                        if $self->dataSetExists(($remote ? "$remote:" : '') . $rebasedBackup);
                    $self->zLog->debug("sendRecvSnapshots(): synczbe=on: preserving empty destination clone $dstDataSetPath as $rebasedBackup before origin-aware receive");
                    my $rebaseOk = eval {
                        $zoned->(sub {
                            $self->$runZfsCmd($remote, ['rename', $dstDataSetPath, $rebasedBackup],
                                "ERROR: cannot rename $dstDataSetPath to $rebasedBackup");
                            $self->$zonedForget($remote, $dstDataSetPath);
                            $self->$runZfsCmd($remote, ['inherit', 'zoned', $rebasedBackup],
                                "ERROR: cannot inherit 'zoned' on $rebasedBackup");
                        });
                        1;
                    };
                    if (!$rebaseOk) {
                        my $err = $@;
                        $rollbackRebase->();
                        die $err;
                    }
                    my ($originRemote, $originPath) = $splitHostDataSet->($dst_origin_snap);
                    $recvOrigin = $originPath;
                }
            } else {
                # If the origin dataset is a part of this backup set (so it
                # is mapped to some destination), but was not replicated yet
                # (e.g. it is processed later in this round), then signal
                # the caller that this dataset can be retried later, instead
                # of making a standalone copy that would need rebasing.
                my $originDs = $srcDataSet_origin;
                $originDs =~ s/\@.*$//;
                my $cb = $self->getDstDataSetForSrcDataSet;
                my $mapped = $cb ? eval { $cb->($originDs, $dstName) } : undef;
                if ($mapped && !$self->dataSetExists($dstDataSet)) {
                    Mojo::Exception->throw(SYNCZBE_DEFERRED_PREFIX . "origin snapshot $srcDataSet_origin of $srcDataSet is not on destination yet (expected in $mapped)");
                }
                $self->zLog->warn("sendRecvSnapshots(): synczbe=on: could not find origin snapshot for equivalent of $srcDataSet on destination");
            }
        } elsif (!$srcDataSet_origin && !$self->dataSetExists($dstDataSet)) {
            # Source is not a clone (it was promoted or created fresh),
            # but destination dataset does not exist yet.
            my ($dstParent) = $dstDataSetPath =~ /^(.*)\/[^\/]+$/;

            # Phase 1 of contrib/synczbe: align the history owners (tips).
            # If the destination has exactly one dataset which is a history
            # owner (not a clone) under the same parent, and on the source
            # that same-named dataset is a clone of this source dataset (that
            # is, the source tip was promoted after the destination tip got
            # backed up), then we make the destination tip be a clone of the
            # source tip name: clone its snapshot (known as origin on source)
            # into the new name and promote it, so the new name owns history.
            # If the origin snapshot is not on that destination dataset, we
            # rename it instead.
            #
            # Families of datasets under one parent (e.g. openindiana-*,
            # debian-* and freebsd-* boot environments) are independent: a
            # destination tip qualifies only if the source says that its
            # same-named dataset is a clone of a snapshot of this dataset,
            # and the destination tip has the snapshot with the same GUID
            # (not just the same name, as regular znapzend snapshot names
            # are identical in every family). Tips of other families do
            # not qualify and are left alone.
            my $aligned = 0;
            my @ambiguousTips;
            my ($srcRemote, $srcPath) = $splitHostDataSet->($srcDataSet);
            my ($srcParent) = $srcPath =~ /^(.*)\/[^\/]+$/;

            # Names of datasets on the source under the same parent (as
            # bare names): used to tell a ".bak" leftover on destination
            # (e.g. made by the rebase above, ignored as a candidate) from
            # a family which is named like that on the source too (such
            # a family is handled like any other one).
            my %srcSiblingNames;
            if (defined $srcParent) {
                my $so = eval { $self->listDataSetOrigins(($srcRemote ? "$srcRemote:" : '') . $srcParent) } // {};
                for my $n (keys %$so) {
                    my ($b) = $n =~ /([^\/]+)$/;
                    $srcSiblingNames{$b} = 1 if defined $b;
                }
            }
            # Is the destination dataset an old copy kept by name, which
            # does not correspond to anything on source?
            my $isBackupLeftover = sub {
                my $ds = shift;
                return 0 if $ds !~ /\.bak(\.[^\/.]+)?$/;
                my ($b) = $ds =~ /([^\/]+)$/;
                return 0 if defined($b) && $srcSiblingNames{$b};
                $self->zLog->debug("sendRecvSnapshots(): synczbe=on: ignoring $ds as a candidate for $dstDataSetPath: it looks like a \".bak\" leftover, and there is no such dataset on source");
                return 1;
            };
            if ($srcPath =~ /\.bak(\.[^\/.]+)?$/) {
                $self->zLog->info("sendRecvSnapshots(): synczbe=on: source $srcDataSet is named like a \".bak\" leftover, but is handled like any other dataset; on destination, same-named \".bak\" datasets are used as candidates only if the source has them too");
            }
            if (defined $dstParent && defined $srcParent) {
                my $srcOrigins = eval { $self->listDataSetOrigins(($srcRemote ? "$srcRemote:" : '') . $srcParent) } // {};
                my $dstOrigins = eval { $self->listDataSetOrigins(($remote ? "$remote:" : '') . $dstParent) } // {};
                my @dstTips = grep { $_ ne $dstParent && $_ ne $dstDataSetPath && !defined($dstOrigins->{$_}) && !$isBackupLeftover->($_) } sort keys %$dstOrigins;

                # Qualifying tips: [ destination tip, origin snapshot name
                # on source, snapshot of that tip with same GUID (if any) ]
                my @qualified;
                for my $dstTip (@dstTips) {
                    my ($tipBase) = $dstTip =~ /([^\/]+)$/;
                    my $srcTipOrigin = $srcOrigins->{$srcParent . '/' . $tipBase};
                    next if !$srcTipOrigin || $srcTipOrigin !~ /^\Q$srcPath\E\@(.+)$/;
                    my $originSnap = $1;
                    my $originGuid = $self->getSnapshotGuid(($srcRemote ? "$srcRemote:" : '') . $srcTipOrigin);
                    my $tipSnap;
                    if (defined $originGuid) {
                        for my $pair (@{$self->listSnapshotGuids(($remote ? "$remote:" : '') . $dstTip)}) {
                            if ($pair->[1] eq $originGuid) { $tipSnap = $pair->[0]; last; }
                        }
                    } elsif ($self->snapshotExists(($remote ? "$remote:" : '') . $dstTip . '@' . $originSnap)) {
                        $tipSnap = $dstTip . '@' . $originSnap;
                    }
                    push @qualified, [$dstTip, $originSnap, $tipSnap];
                }
                # Several tips of one family: can not tell which to align with
                @ambiguousTips = map { $_->[0] } @qualified if scalar(@qualified) > 1;

                if (scalar(@qualified) == 1) {
                    my ($dstTip, $originSnap, $tipSnap) = @{$qualified[0]};
                    {
                        my $doClone = defined $tipSnap;
                        if ($doClone) {
                            $self->zLog->debug("sendRecvSnapshots(): synczbe=on: under destination parent $dstParent, clone ${tipSnap} as $dstDataSetPath and promote it");
                            $zoned->(sub {
                                $self->$runZfsCmd($remote, ['clone', $tipSnap, $dstDataSetPath],
                                    "ERROR: cannot clone ${tipSnap} to $dstDataSetPath");
                                $self->$runZfsCmd($remote, ['promote', $dstDataSetPath],
                                    "ERROR: cannot promote $dstDataSetPath");
                            });
                            $lastCommon = $srcPath . '@' . $originSnap;
                            $aligned = 1;
                        } else {
                            $self->zLog->debug("sendRecvSnapshots(): synczbe=on: origin snapshot ${originSnap} is not on destination $dstTip, so rename it to $dstDataSetPath instead of clone and promote");
                            $zoned->(sub {
                                $self->$runZfsCmd($remote, ['rename', $dstTip, $dstDataSetPath],
                                    "ERROR: cannot rename $dstTip to $dstDataSetPath");
                                # If we disarmed it, do not restore under old name
                                if ($self->$zonedForget($remote, $dstTip)) {
                                    $self->$runZfsCmd($remote, ['inherit', 'zoned', $dstDataSetPath],
                                        "ERROR: cannot inherit 'zoned' on $dstDataSetPath");
                                }
                            });
                            # Reevaluate what we have in the renamed dataset
                            my ($ls, $lc, $dc) = $self->lastAndCommonSnapshots($srcDataSet, $dstDataSet, $snapFilter, $lastSnapshotToSee);
                            if ($lc) {
                                $lastCommon = $lc;
                                $dstSnapCount = $dc;
                                $aligned = 1;
                            }
                        }
                    }
                }
            }

            # Otherwise, look for existing destination datasets under the same
            # parent that share a snapshot with the source: matched by GUID,
            # so same-named snapshots of unrelated families do not count.
            # For a missing child dataset, also search the enclosing backup
            # tree: its matching history may currently be under another boot
            # environment (e.g. the previous environment's /var dataset).
            # The sibling sharing the newest snapshot of the source wins; if
            # several share that very snapshot (e.g. an older copy kept as
            # ".bak" is not counted unless source has such a name too, but
            # two live copies are), we can not
            # tell which one is right and refuse to guess.
            if (defined $dstParent && !$aligned) {
                my @searchRoots = ($dstParent);
                if (!$self->dataSetExists($dstDataSet)) {
                    my $mapDstDataSet = $self->getDstDataSetForSrcDataSet;
                    my $srcRoot = $srcDataSet;
                    my $mappedSearchRoot;
                    if ($mapDstDataSet) {
                        while ($srcRoot =~ /^(.*)\/[^\/]+$/) {
                            $srcRoot = $1;
                            my $mapped = eval { $mapDstDataSet->($srcRoot, $dstName) };
                            last if !$mapped;
                            my ($mappedRemote, $mappedPath) = $splitHostDataSet->($mapped);
                            last if ($mappedRemote // '') ne ($remote // '');
                            $mappedSearchRoot = $mappedPath;
                        }
                    }

                    if ($mappedSearchRoot) {
                        push @searchRoots, $mappedSearchRoot;
                    } else {
                        # Direct callers may not provide the mapping callback;
                        # retain a small nearby search in that case.
                        my $root = $dstParent;
                        for (1 .. 2) {
                            ($root) = $root =~ /^(.*)\/[^\/]+$/;
                            last if !defined($root) || $root !~ /\//;
                            push @searchRoots, $root;
                        }
                    }
                }

                my (@existingDst, %seenDst);
                for my $root (@searchRoots) {
                    my $underRoot = eval { $self->listDataSets($remote, $root, 1) };
                    next if !$underRoot || ref($underRoot) ne 'ARRAY';
                    for my $dataset (@$underRoot) {
                        push @existingDst, $dataset if !$seenDst{$dataset}++;
                    }
                }

                if (@existingDst) {
                    my @srcPairs = @{$self->listSnapshotGuids($srcDataSet)};
                    my %srcIndex;
                    for my $i (0 .. $#srcPairs) { $srcIndex{$srcPairs[$i][1]} = $i; }

                    my $found_dst_snap = undef;
                    my $found_src_snap = undef;
                    my $found_idx = -1;
                    my @found_siblings;
                    for my $sibling (@existingDst) {
                        next if $sibling eq $dstParent;
                        next if $sibling eq $dstDataSetPath;
                        next if $isBackupLeftover->($sibling);
                        my $best = -1;
                        my $best_snap;
                        for my $pair (@{$self->listSnapshotGuids(($remote ? "$remote:" : '') . $sibling)}) {
                            next if !exists $srcIndex{$pair->[1]};
                            if ($srcIndex{$pair->[1]} > $best) {
                                $best = $srcIndex{$pair->[1]};
                                $best_snap = $pair->[0];
                            }
                        }
                        next if $best < 0;
                        if ($best > $found_idx) {
                            $found_idx = $best;
                            $found_dst_snap = ($remote ? "$remote:" : '') . $best_snap;
                            $found_src_snap = $srcPairs[$best][0];
                            @found_siblings = ($sibling);
                        } elsif ($best == $found_idx) {
                            push @found_siblings, $sibling;
                        }
                    }

                    if (scalar(@found_siblings) > 1) {
                        @ambiguousTips = @found_siblings;
                        $found_dst_snap = undef;
                    }

                    if ($found_dst_snap) {
                        my ($rem_snap, $dst_clone_from) = $splitHostDataSet->($found_dst_snap);
                        $self->zLog->debug("sendRecvSnapshots(): synczbe=on: cloning destination from sibling snapshot $dst_clone_from to create $dstDataSetPath, and promoting it");
                        $zoned->(sub {
                            $self->$runZfsCmd($remote, ['clone', $dst_clone_from, $dstDataSetPath],
                                "ERROR: cannot clone $dst_clone_from to $dstDataSetPath");
                            $self->$runZfsCmd($remote, ['promote', $dstDataSetPath],
                                "ERROR: cannot promote $dstDataSetPath");
                        });
                        $lastCommon = $found_src_snap;
                    }
                }
            }

            # Layout sanity check (see contrib/synczbe): several candidate
            # datasets of the same family (related by snapshot GUIDs or the
            # origin relation) on destination, and nothing to tell which one
            # to build upon. Receiving a full copy here would make yet
            # another independent history, so refuse and explain. Datasets
            # of other families do not count, so a new family is just sent.
            # (The exception text starts the same as before for log parsers.)
            if (!$lastCommon && scalar(@ambiguousTips)) {
                Mojo::Exception->throw("ERROR: ambiguous layout on destination for $dstDataSetPath (source $srcDataSet): "
                    . "found several related datasets under $dstParent, any of which could continue the history of the source: "
                    . join(', ', @ambiguousTips)
                    . ". Move the obsolete ones "
                    . "away (e.g. 'zfs rename X X.bak') or promote the one to keep, then retry");
            }
        }
    }

    if (!$lastCommon and $dstSnapCount) {
        if ($allowDestRollback == 2) {
            # Asked to enforce if needed... is needed now
            $self->zLog->warn('WARNING: snapshot(s) exist on destination, but '
                . 'no common found on source and destination: was requested '
                . 'to clean up destination ' . $dstDataSet . ' (i.e. destroy '
                . 'existing snapshots that match the znapzend filter)');
            # TOTHINK: Maybe a "zfs rollback" to the oldest dst snapshot
            # and then removing it in one act is better for performance?
            # Can be destructive for man-named snapshots (if any) though...
            $self->destroySnapshots ($self->listSnapshots($dstDataSet, $snapFilter, undef));
            # If there are any manually created snapshots, with names not
            # matched by filter, `zfs recv -F` below would likely fail.
            # Still it is up to admins/users then to clean what they made,
            # we only mutilate automatically what we made automatically.

            # Reevaluate what is there now and look at all snapshots,
            # e.g. the manually named snapshots may be common to src
            # and dst, to have a starting point for such resync
            ($lastSnapshot, $lastCommon, $dstSnapCount)
                = $self->lastAndCommonSnapshots($srcDataSet, $dstDataSet, qr/.*/, $lastSnapshotToSee);
            my $dstSnapCountAll = scalar($self->listSnapshots($dstDataSet, qr/.*/, undef));
            # We do not throw/error here because snapshots may help sync
            $self->zLog->warn('ERROR: some snapshot(s) not covered '
                    . 'by znapzend filter still exist on destination: '
                    . 'this should be judged and fixed by the sysadmin '
                    . '(i.e. destroy manually named snapshots); '
                    . 'the zfs send+receive would likely fail below!'
                    ) if (!$lastCommon && $dstSnapCountAll>0);
        } else {
            Mojo::Exception->throw('ERROR: snapshot(s) exist on destination, but '
            . 'no common found on source and destination: clean up destination '
            . $dstDataSet . ' (i.e. destroy existing snapshots)');
        }
    }

    ($dstMbuffer, $dstMbufferPort) = split /:/, $dstMbuffer, 2;

    my @cmd;
    if ($lastCommon){
        @cmd = ([@{$self->priv}, 'zfs', 'send', @sendOpt, $incrOpt, $lastCommon, $lastSnapshot]);
    }
    else{
        @cmd = ([@{$self->priv}, 'zfs', 'send', @sendOpt, $lastSnapshot]);
    }

    # If we are using synczbe and found a common ancestor that is NOT on
    # the destination dataset itself, but exists elsewhere on the destination
    # pool, receive into a clone of its equivalent destination snapshot.
    if (!$self->dataSetExists($dstDataSet) && $synczbe eq 'on' && $lastCommon && $lastCommon =~ /\@/) {
        # Re-evaluate, in case something changed; rely on freshest possible data:
        my $srcDataSet_origin = $self->getDataSetOrigin($srcDataSet);
        if ($srcDataSet_origin && $srcDataSet_origin eq $lastCommon) {
            # Source is a clone of $lastCommon.
            # Find where $lastCommon is on the destination.
            my $dst_base_snap = $findDstOriginSnap->($lastCommon);

            if ($dst_base_snap) {
                my ($remote_snap, $dst_base_snap_path) = $splitHostDataSet->($dst_base_snap);
                # If there is no increment to apply, create the clone directly.
                if ($lastSnapshot eq $lastCommon) {
                    $self->zLog->debug("sendRecvSnapshots(): creating clone $dstDataSet from $dst_base_snap_path");
                    my $cloneOk = eval {
                        $zoned->(sub {
                            $self->$runZfsCmd($remote, ['clone', $dst_base_snap_path, $dstDataSetPath],
                                "ERROR: cannot clone $dst_base_snap_path to $dstDataSetPath");
                        });
                        1;
                    };
                    if (!$cloneOk) {
                        my $err = $@;
                        # Do not leave the rebased destination moved away
                        $rollbackRebase->();
                        die $err;
                    }
                    $self->setSnapshotProperties($lastCommon, \%snapshotSynced);
                    return 1;
                }

                # Receiving into a pre-created clone fails with zfs recv -F.
                # Let receive create the destination clone from its equivalent
                # origin snapshot instead.
                $recvOrigin = $dst_base_snap_path;
            } else {
                $self->zLog->warn("sendRecvSnapshots(): dstDataSet did not exist yet, could not find which origin to clone it from (srcDataSet=$srcDataSet, lastCommon=$lastCommon, srcDataSet_origin=$srcDataSet_origin)");
            }
        }
    }

    # A missing destination which could not be made as a clone of anything
    # (e.g. a child dataset which appeared in a boot environment after some
    # iterations) would have to be sent from scratch as a new dataset. That
    # is what autoCreation is for, so without it we refuse and report.
    if ($synczbe eq 'on' && !$autoCreation && !defined $recvOrigin
        && !$self->dataSetExists($dstDataSet)) {
        Mojo::Exception->throw(SYNCZBE_NOCREATE_PREFIX
            . "destination dataset $dstDataSet for $srcDataSet does not exist and could not be created as a clone "
            . "of any existing destination snapshot; not sending it as a new dataset from scratch because "
            . "autoCreation is not enabled (enable it, or create/clone the dataset on destination manually)");
    }

    push @recvOpt, '-o', "origin=$recvOrigin" if defined $recvOrigin;

    # With synczbe=on, the receiving is done with the "zoned" property of the
    # destination disarmed (if it was set), and if that fails after we moved
    # an existing destination away to rebase it, that one is put back.
    my $recvOk = eval { $zoned->(sub {

        # if mbuffer port is set for this destination (or inherited by it
        # from the legacy "mbuffer" setting), we run in 'network mode'
        if ($remote && $dstMbufferPort && $dstMbuffer ne 'off' && $srcMbuffer eq 'off'){
            # Not a fatal situation - we have SSH anyway, to spawn that remote
            # mbuffer. The "problem" is that we would encrypt the data by SSH,
            # which may be a bit of useless overhead in a trusted LAN.
            $self->zLog->warn('WARNING: remote destination ' . $dstName
                . ' at ' . $remote . ' asked for port-to-port mbuffer connection,'
                . ' but no local path to mbuffer program was set on source.'
                . ' Will try to use the usual SSH tunnel for data instead.');
        }

        if ($remote && $dstMbufferPort && $dstMbuffer ne 'off' && $srcMbuffer ne 'off'){
            my $recvPid;

            my @recvCmd = $self->$buildRemoteRefArray($remote, [$dstMbuffer, @{$self->mbufferParam},
                $dstMbufferSize, @dstMbufferParamExtra, '-4', '-I', $dstMbufferPort], [@{$self->priv}, 'zfs', 'recv', @recvOpt, $dstDataSetPath]);

            my $cmd = $shellQuote->(@recvCmd);

            my $subprocess = Mojo::IOLoop::Subprocess->new;
            $subprocess->run(
                #receive worker fork
                sub {
                    print STDERR "# " . ($self->noaction ? "WOULD # " : "" ) . "$cmd\n" if $self->debug;

                    system($cmd)
                        && Mojo::Exception->throw('ERROR: executing receive process') if !$self->noaction;
                },
                #callback
                sub {
                    my ($subprocess, $err) = @_;
                    $self->zLog->debug("receive process on $remote done ($recvPid)");
                    Mojo::Exception->throw($err) if $err;
                }
            );
            #spawn event
            $subprocess->on(
                spawn => sub {
                    my ($subprocess) = @_;
                    my $pid = $subprocess->pid;

                    $recvPid = $pid;

                    $remote =~ s/^[^@]+\@//; #remove username if given
                    $self->zLog->debug("receive process on $remote spawned ($pid)");

                    push @cmd, [$srcMbuffer, @{$self->mbufferParam}, $srcMbufferSize,
                        @srcMbufferParamExtra, '-O', "$remote:$dstMbufferPort"];

                    $cmd = $shellQuote->(@cmd);

                    print STDERR "# " . ($self->noaction ? "WOULD # " : "" ) . "$cmd\n" if $self->debug;
                    return if $self->noaction;

                    my $retryCounter = int($self->connectTimeout / $self->sendDelay) + 1;
                    while ($retryCounter--){
                        #wait so remote mbuffer has enough time to start listening
                        sleep $self->sendDelay;
                        system($cmd) || last;
                    }

                    $retryCounter <= 0 && Mojo::Exception->throw("ERROR: cannot send snapshots to $dstDataSet"
                        . ($remote ? " on $remote" : ''));
                }
            );
            #error event
            $subprocess->on(
                error => sub {
                    my ($subprocess, $err) = @_;
                    die $err;
                }
            );
            #start subprocess event loop
            $subprocess->ioloop->start if !$subprocess->ioloop->is_running;
        }
        else {
            my $srcMbCmd = [$srcMbuffer, @{$self->mbufferParam}, $srcMbufferSize, @srcMbufferParamExtra];
            my @dstMbCmd = $dstMbuffer ne 'off' ? ([$dstMbuffer, @{$self->mbufferParam}, $dstMbufferSize, @dstMbufferParamExtra]) : () ;
            my $recvCmd = [@{$self->priv}, 'zfs', 'recv' , @recvOpt, $dstDataSetPath];

            if ($srcMbuffer ne 'off') {
                push @cmd, $srcMbCmd;
            }
            push @cmd,  $self->$buildRemoteRefArray($remote, @dstMbCmd, $recvCmd);

            my $cmd = $shellQuote->(@cmd);
            print STDERR "# " . ($self->noaction ? "WOULD # " : "" ) . "$cmd\n" if $self->debug;

            if (!$self->noaction) {
                system($cmd) == 0 or Mojo::Exception->throw("ERROR: cannot send snapshots to $dstDataSetPath"
                    . ($remote ? " on $remote" : ''));
            }
        }

    }); 1; };
    if (!$recvOk) {
        my $recvErr = $@;
        $rollbackRebase->();
        die $recvErr;
    }

    # If we are here, send succeeded; apply finishing touches:
    if ($synczbe eq 'on') {
        # Re-evaluate, in case something changed; rely on freshest possible data:
        my $srcDataSet_origin = $self->getDataSetOrigin($srcDataSet);
        if (!$srcDataSet_origin) {
            # Source is NOT a clone (it was promoted or created fresh).
            # Check if destination IS a clone.
            my $dstOrigin = $self->getDataSetOrigin($dstDataSet);
            if ($dstOrigin) {
                $self->zLog->debug("sendRecvSnapshots(): synczbe=on, source is NOT a clone but destination is (origin=$dstOrigin). Promoting destination.");
                $zoned->(sub {
                    $self->$runZfsCmd($remote, ['promote', $dstDataSetPath],
                        "ERROR: cannot promote $dstDataSet");
                });
            }
        }
    }
    $self->setSnapshotProperties($lastSnapshot, \%snapshotSynced);

    return 1;
}

sub filterPropertyNames {
    # This routine is a helper for getXproperties to allow easy passing of
    # specific properties we are interested to `zfs get`, to optimize some
    # code around that. As an input it can get either:
    # * string that would be passed through as is (after some sanitization);
    # * array of strings that would be concatenated into a comma-separated
    #   string with our name-space propertyPrefix (e.g. "org.znapzend:...")
    #   prepended if needed;
    # * undef for defaulting to 'all'
    # Returns a string safe to pass into `zfs get`
    my $self = shift;
    my $propnames = shift;

    my $propertyPrefix = $self->propertyPrefix;

    if ($propnames) {
        if (ref($propnames) eq 'ARRAY') {
            if (scalar(@$propnames) > 0) {
                my $propstring = '';
                for my $propname (@$propnames) {
                    next if !defined($propname);
                    chomp $propname;

                    if ($propname eq '') {
                        $self->zLog->warn("=== filterPropertyNames(): got an empty propname in array");
                        next;
                    }

                    if ($propname eq 'all') {
                        # TOTHINK: Note that this short-circuiting "as is"
                        # forbids a scenario where we would fetch all zfs
                        # properties to cache them, and then iterate looking
                        # that all specific names have been discovered.
                        # If such needs arise, redefine this here and in
                        # callers checking for 'all' to also handle split(',').
                        $self->zLog->warn("=== filterPropertyNames(): got an 'all' propname in array, any filtering will be moot");
                        return 'all';
                    }

                    if ( $propname =~ /^$propertyPrefix\:/ ) {
                        1; # no-op, all good, use as is
                    } elsif ( $propname =~ /:/ ) {
                        $self->zLog->warn("=== filterPropertyNames(): got a propname not from our namespace: $propname");
                    } else {
                        $propname = $propertyPrefix . ':' . $propname;
                    }

                    if ($propstring eq '') {
                        $propstring = $propname;
                    } else {
                        $propstring .= ',' . $propname;
                    }
                }
                $propnames = $propstring;
                $propnames =~ s/[\s]+//g;
            } else {
                # Got an array, but it was empty
                $propnames = undef; # default below
            }
        } else {
            # Assume string, pass verbatim; strip whitespaces for safety
            $propnames =~ s/[\s]+//g ;
        }
    }

    if ( !(defined($propnames)) || !($propnames) || ($propnames eq '') ) {
        $propnames = 'all';
    }

    return $propnames;
}

sub getDataSetProperties {
    # This routine finds properties of datasets (filesystem, volume) that
    # are name-spaced with our propertyPrefix (e.g. "org.znapzend:...")
    my $self = shift;
    my $dataSet = shift;
    my $recurse = shift; # May be not passed => undef
    my $inherit = shift; # May be not passed => undef

    my @propertyList;
    my $propertyPrefix = $self->propertyPrefix;

    my @list;
    $self->zLog->debug("=== getDataSetProperties():\n"
        . "\trecurse=" . Dumper($recurse)
        . "\tinherit=" . Dumper($inherit)
        . "\tDS=" . Dumper($dataSet)
        . "\tlowmemRecurse=" . $self->lowmemRecurse
        ) if $self->debug;

    if (!defined($recurse)) {
        $recurse = 0;
    }

    if (!defined($inherit)) {
        $inherit = 0;
    }

    # Note: Before the recursive and multiple dataset support we either
    # used the provided dataSet name "as is" trusting it exists (failed
    # later if not), or called listDataSets() to list everything on the
    # system from `zfs` (also ensuring stuff exists). So we still do.
    # Before the recursive the @list must have had individual dataset
    # names, passed directly, or subsequently recursively listed above,
    # to assign into the discovered list elements. So no recursion was
    # needed in the logic below. Now we recurse by default to call `zfs`
    # as rarely as we can and so complete faster. However, on systems
    # with too many datasets this can exhaust the memory available to
    # the process, and/or time out. To defend against this, we optionally
    # can fall back to a big list of individual dataset names found by
    # recursive listDataSets() invocations instead.
    #
    # If both recurse and inherit are specified, behavior depends on
    # the dataset(s) whose name is passed. If the dataset has a local
    # or inherited-from-local backup plan, the recursion stops here.
    # If it has no plan (e.g. pool root dataset), we should recurse and
    # report all children with a "local" backup plan (ignore inherit).
    # Note that listDataSets(), optionally used below for either full
    # or selective listing of datasets seen by the system, does not
    # have a say in this dilemma ("zfs list" does not care about the
    # "source" of a property, only "zfs get" used in this routine does).
    #
    if (defined($dataSet) && $dataSet) {
        if (ref($dataSet) eq 'ARRAY') {
            $self->zLog->debug("=== getDataSetProperties(): Is array...") if $self->debug;
            if ($self->lowmemRecurse && $recurse) {
                my $listds = $self->listDataSets(undef, $dataSet, $recurse);
                if (scalar(@{$listds}) == 0) {
                    $self->zLog->debug("=== getDataSetProperties(): Failed to get data from listDataSets()") if $self->debug;
                    return \@propertyList;
                }
                push (@list, @{$listds});
                $recurse = 0;
                $inherit = 0;
            } else {
                if ( (scalar(@$dataSet) > 0) && (defined(@$dataSet[0])) ) {
                    push (@list, @$dataSet);
                } else {
                    $self->zLog->debug("=== getDataSetProperties(): skip array context: value(s) inside undef...") if $self->debug;
                }
            }
        } else {
            # Assume a string, per usual invocation
            $self->zLog->debug("=== getDataSetProperties(): Is string...") if $self->debug;
            if ($self->lowmemRecurse && $recurse) {
                my $listds = $self->listDataSets(undef, $dataSet, $recurse);
                if (scalar(@{$listds}) == 0) {
                    $self->zLog->debug("=== getDataSetProperties(): Failed to get data from listDataSets()") if $self->debug;
                    return \@propertyList;
                }
                push (@list, @{$listds});
                $recurse = 0;
                $inherit = 0;
            } else {
                if ($dataSet ne '') {
                    push (@list, ($dataSet));
                } else {
                    $self->zLog->debug("=== getDataSetProperties(): skip string context: value inside is empty...") if $self->debug;
                }
            }
        }
    } else {
        $self->zLog->debug("=== getDataSetProperties(): no dataSet argument passed") if $self->debug;
    }

    if (scalar(@list) == 0) {
        $self->zLog->debug("=== getDataSetProperties(): List all local datasets on the system...") if $self->debug;
        my $listds = $self->listDataSets();
        if (scalar(@{$listds}) == 0) {
            $self->zLog->debug("=== getDataSetProperties(): Failed to get data from listDataSets()") if $self->debug;
            return \@propertyList;
        }
        push (@list, @{$listds});
        $recurse = 0;
        $inherit = 0;
    }

    # Iterate every dataset pathname found above, e.g.:
    # * (no args/empty/undef arg) all filesystem/volume datasets on all locally
    #   imported pools, and now recurse==0 and inherit==0 is enforced
    # * (with args and with recursion originally, but lowmemRecurse enabled)
    #   one or more filesystem/volume named datasets and their children found
    #   via zfs list, and now recurse==0 and inherit==0 is enforced
    # * (finally) one or more named datasets from args, with recursion and
    #   inheritance settings to be processed below
    # Depending on inherit (and each dataset referenced in $listElem), pick
    # either datasets that have a backup plan in their arguments with a
    # "local" source, or those that have one inherited from a local (stop
    # at a topmost such then).
    # TODO/FIXME: There may be no support for new backup plan definitions
    # inside a tree that has one above, and/or good grounds for conflicts.
    my %cachedInheritance; # Cache datasets that we know to define znapzend attrs (if inherit mode is used)
    for my $listElem (@list){
        $self->zLog->debug("=== getDataSetProperties(): Looking under '$listElem' with "
            . "zfsGetType='" . $self->zfsGetType . "', "
            . "'$recurse' recursion mode and '$inherit' inheritance mode")
            if $self->debug;
        my %properties;
        # TODO : support "inherit-from-local" mode
        my @cmd = (@{$self->priv}, qw(zfs get -H));
        if ($recurse) {
            push (@cmd, qw(-r));
        }
        if ($inherit) {
            push (@cmd, qw(-s), 'local,inherited');
        } else {
            push (@cmd, qw(-s local));
        }
        if ($self->zfsGetType) {
            push (@cmd, qw(-t), 'filesystem,volume');
        }
        push (@cmd, qw(-o), 'name,property,value,source', 'all', $listElem);
        print STDERR '# ' . join(' ', @cmd) . "\n" if $self->debug;
        # Really a rare event, not to confuse with just
        # getting no properties or bad zfs CLI args
        open my $props, '-|', @cmd or Mojo::Exception->throw("ERROR: could not execute zfs to get properties from $listElem");
        # NOTE: Code below assumes that the listing groups all items of one dataset together
        my $prev_srcds = "";
        my $prevSkipped_srcds = "";
        while (my $prop = <$props>){
            chomp $prop;
            if ( (!$self->zfsGetType) && ($prop =~ /^\S+@\S+\s/) ) {
                # Filter away snapshot properties ASAP
                #$self->zLog->debug("=== getDataSetProperties(): SKIP: '$prop' "
                #    . "because it is a snapshot property") if $self->debug;
                next;
            }
            # NOTE: This regex assumes the dataset names do not have trailing whitespaces
            my ($srcds, $key, $value, $sourcetype, $tail) = $prop =~ /^(.+)\s+\Q$propertyPrefix\E:(\S+)\s+(.+)\s+(local|inherited from )(.*)$/ or next; ### |received|default|-
            # If we are here, the property name (key) is under $propertyPrefix
            # namespace. So this dataset has at least one "interesting" prop...

            # Check if we have inherit mode and should spend time
            # and memory about cached data (selective trimming)
            if ($inherit && $sourcetype ne 'local') {
                # We should trim (non-local) descendants of a listed dataset
                # so as to not define the whole world as if having explicit
                # backup plans configured
                if (defined($cachedInheritance{"$srcds\tattr:source"})) {
                    # We've already seen a line of this and decided to skip it
                    if ($prevSkipped_srcds ne $srcds && $self->debug) {
                        $self->zLog->debug("=== getDataSetProperties(): SKIP: '$srcds' "
                            . "because it is already skipped");
                    }
                    $prevSkipped_srcds = $srcds;
                    next;
                }
                my $srcdsParent = $srcds;
                $srcdsParent =~ s,/[^/]+$,,; # chop off the tail (if any - none on root datasets)
                if (defined($cachedInheritance{"$srcdsParent\tattr:source"})) {
                    if ($prevSkipped_srcds ne $srcds && $self->debug) {
                        # Even if we recurse+inherit, we do not need to return
                        # dozens of backup configurations, one for each child.
                        # The backup activity would recurse from the topmost.
                        $self->zLog->debug("=== getDataSetProperties(): SKIP: '$srcds' "
                            . "because parent config '$srcdsParent' is already listed ("
                            . $cachedInheritance{"$srcdsParent\tattr:source"} .")");
                    }
                    $cachedInheritance{"$srcds\tattr:source"} = "${sourcetype}${tail}";
                    $prevSkipped_srcds = $srcds;
                    # TODO/THINK: Do we assume that a configured dataset has ALL fields
                    # "local" via e.g. znapzendzetup, or if in case of recursion we can
                    # have a mix of inherited and local? Sounds probable for "enabled"
                    # property at least. Maybe we should not chop this away right here,
                    # but do a smarter analysis below in SAVE/SAVE-LAST blocks instead.
                    %properties = ();
                    next;
                }
            }

            $self->zLog->debug("=== getDataSetProperties(): FOUND: '$srcds' => '$key' == '$value' (source: '${sourcetype}${tail}')") if $self->debug;
            if ($srcds ne $prev_srcds) {
                if (%properties && $prev_srcds ne ""){
                    # place source dataset on list, too. so we know where the properties are from...
                    $self->zLog->debug("=== getDataSetProperties(): SAVE: '$prev_srcds'") if $self->debug;
                    $properties{src} = $prev_srcds;
                    # Note: replacing %properties completely proved hard,
                    # it just pushed references to same object for many
                    # really-found datasets. So we make unique copies and
                    # push them instead.
                    my %newProps = %properties;
                    push @propertyList, \%newProps;
                    %properties = ();
                    if ($inherit) {
                        # We've just had a successful save of 1+ attrs we chose
                        # to keep, so should trim descendants above.
                        # TODO: Track somehow else? We effectively save the
                        # source of last seen property here, but are really
                        # interested if this dataset is end of tree walk
                        # (as far as non-local attrs go)...
                        # TODO! Even worse, we now check the new line's source
                        # type and tail, not the prev-dataset's ones. It doesn't
                        # matter much at the moment, as we now only care about it
                        # being set, but can matter after TODO/THINK note above.
                        $cachedInheritance{"$prev_srcds\tattr:source"} = "${sourcetype}${tail}";
                    }
                }
                $prev_srcds = $srcds;
            }
            # We are okay to use this dataset if:
            # * sourcetype == local (any inheritance value)
            # * sourcetype == inherited* and the tail names a dataset whose value for the property is local (and inheritance is allowed)
            # A bit of optimization (speed vs mem tradeoff) is to cache seen
            # property sources (as magic int values); do not bother if not in
            # inheritance mode at all.
            my $inheritKey = "$srcds\t$key"; # TODO: lowmemInherit => "$srcds" ?
            if ($inherit) {
                if (!defined($cachedInheritance{$inheritKey})) {
                    if ($sourcetype eq 'local') {
                        # this DS defines this property
                        $cachedInheritance{$inheritKey} = 1;
                    } else {
                        # inherited from something... technically there are other
                        # categories too (default, received) but we only care to
                        # not run "zfs get" in vain for known misses
                        $cachedInheritance{$inheritKey} = 2;
                    }
                }
            }
            if ($sourcetype eq 'local') {
                $properties{$key} = $value;
            } else {
                # Not a local...
#                print STDERR "NAL: '$inherit' && '$sourcetype' eq 'inherited from ' && '$tail' ne ''\n" if $self->debug;

                if ($inherit && $sourcetype eq 'inherited from ' && $tail ne '') {
                    my $tail_inheritKey = "$tail\t$key"; # TODO: lowmemInherit => "$tail" ?

                    if (!defined($cachedInheritance{$tail_inheritKey})) {
                        # Call zfs get for $tail, fetch all interesting attrs while at it
                        $self->zLog->debug("=== getDataSetProperties(): "
                            . "Looking for '$key' under inheritance source "
                            . "'$tail' to see if it is local there")
                                if $self->debug;
                        my @inh_cmd = (@{$self->priv}, qw(zfs get -H -s local));
                        if ($self->zfsGetType) {
                            push (@inh_cmd, qw(-t), 'filesystem,volume');
                        }
                        # TODO: here and in mock t/zfs, reduce to "-o name,property,source"
                        # or even "-o property,source" when zfsGetType is enabled
                        push (@inh_cmd, qw(-o), 'name,property,value,source',
                            'all', $tail);
                        print STDERR '## ' . join(' ', @inh_cmd) . "\n" if $self->debug;
                        open my $inh_props, '-|', @inh_cmd or Mojo::Exception->throw("ERROR: could not execute zfs to get properties from $tail");
                        while (my $inh_prop = <$inh_props>){
                            chomp $inh_prop;
                            if ( (!$self->zfsGetType) && ($inh_prop =~ /^\S+@\S+\s/) ) {
                                # Filter away snapshot properties ASAP
                                #$self->zLog->debug("=== getDataSetProperties(): SKIP: inherited '$inh_prop' "
                                #    . "because it is a snapshot property") if $self->debug;
                                next;
                            }
                            my ($inh_srcds, $inh_key, $inh_value, $inh_sourcetype, $inh_tail) =
                                $inh_prop =~ /^(.+)\s+\Q$propertyPrefix\E:(\S+)\s+(.+)\s+(local|inherited from |received|default|-)(.*)$/
                                    or next;
                            $self->zLog->debug("=== getDataSetProperties(): FOUND ORIGIN: '$inh_srcds' => '$inh_key' == '$inh_value' (source: '${inh_sourcetype}${inh_tail}')") if $self->debug;
                            my $inh_inheritKey = "$inh_srcds\t$inh_key"; # TODO: lowmemInherit => "$inh_srcds" ?
                            if ($inh_sourcetype eq 'local') {
                                # this DS defines this property
                                $cachedInheritance{$inh_inheritKey} = 1;
                            } else {
                                # inherited from something... technically there are other
                                # categories too (default, received) but we only care to
                                # not run "zfs get" in vain for known misses
                                $cachedInheritance{$inh_inheritKey} = 2;
                            }
                        }
#                    } else {
#                        print STDERR "NAL: '$tail_inheritKey' already defined: " . $cachedInheritance{$tail_inheritKey} . "\n" if $self->debug;
                    }
                    if (defined($cachedInheritance{$tail_inheritKey}) && 1 == $cachedInheritance{$tail_inheritKey}) {
                        # This property comes from a local source
                        if ( $key =~ /^dst_[^_]+$/ ) {
                            # Rewrite destination dataset name shifted same as
                            # this inherited source ($srcds) compared to its
                            # ancestor which the config is inherited from ($tail
                            # in the currently active sanity-checked conditions).
                            if ($srcds =~ /^$tail\/(.+)$/) {
                                $self->zLog->debug("=== getDataSetProperties(): Shifting destination name in config for dataset '$srcds' with configuration inherited from '$tail' : after '$value' will append '/$1'") if $self->debug;
                                $properties{$key} = $value . "/" . $1;
                            } else {
                                # Abort if we can not decide well (better sadly
                                # safe than very-sorry). Not sure if we can get
                                # here... maybe by some zfs clones and promotion?
                                die "The dataset '$srcds' with configuration inherited from '$tail' does not have the latter as ancestor, can't decide how to shift the destination dataset names";
                            }
                        } else {
                            $properties{$key} = $value;
                        }
                    }
                } else {
                    # See some other $props...
                    next;
                }
            }
        }
        if (%properties){
            # place source dataset on list, too. so we know where the properties are from...
            # the last-used dataset is prev_srcds
            $self->zLog->debug("=== getDataSetProperties(): SAVE LAST: '$prev_srcds'") if $self->debug;
            $properties{src} = $prev_srcds;
            my %newProps = %properties;
            push @propertyList, \%newProps;
        }
    }

    $self->zLog->debug("=== getDataSetProperties():\n\tCollected: " . Dumper(@propertyList) ) if $self->debug;

    return \@propertyList;
}

sub setDataSetProperties {
    my $self = shift;
    my $dataSet = shift;
    my $properties = shift;
    my $propertyPrefix = $self->propertyPrefix;

    return 0 if !$self->dataSetExists($dataSet);

    for my $prop (keys %$properties){
        #don't save source dataset as we know the source from the property location
        #also don't save destination validity flags as they are evaluated 'on demand'
        next if $prop eq 'src' || $prop =~ /^dst_[^_]+_valid$/;
        next if !defined($prop);
        next if !defined($properties->{$prop});

        my @cmd = (@{$self->priv}, qw(zfs set), "$propertyPrefix:$prop=$properties->{$prop}", $dataSet);
        print STDERR '# ' . ($self->noaction ? "WOULD # " : "" ) . join(' ', @cmd) . "\n" if $self->debug;
        system(@cmd)
            && Mojo::Exception->throw("ERROR: could not set property $prop on $dataSet") if !$self->noaction;
    }

    return 1;
}

sub deleteDataSetProperties {
    my $self = shift;
    my $dataSet = shift;
    my $propertyPrefix = $self->propertyPrefix;

    return 0 if !$self->dataSetExists($dataSet);
    my $properties = $self->getDataSetProperties($dataSet);

    return 0 if !$properties->[0];

    for my $prop (keys %{$properties->[0]}){
        my @cmd = (@{$self->priv}, qw(zfs inherit), "$propertyPrefix:$prop", $dataSet);
        print STDERR '# ' . ($self->noaction ? "WOULD # " : "" ) . join(' ', @cmd) . "\n" if $self->debug;
        system(@cmd)
            && Mojo::Exception->throw("ERROR: could not reset property $prop on $dataSet") if !$self->noaction;
    }

    return 1;
}

sub getSnapshotProperties {
    # This routine finds properties of snapshots that are name-spaced with
    # our propertyPrefix (e.g. "org.znapzend:...")

    # Note: this code originated as a clone of getDataSetProperties() but
    # that routine grew a lot since then to support recursive, inherited,
    # lowmem and other optional scenarios, and considering dataSet arg as
    # an array of names. Some of those traits may get ported here at least
    # for consistency, where they make sense for ZFS snapshot dataset type.
    my $self = shift;
    my $snapshot = shift;

    # NOTE that it is then up to zfs command to either return only data for the
    # snapshot named in the argument, or also same-named snapshots in children
    # of the dataset this is a snapshot of, so this flag may be effectively
    # ignored by OS, or even actively rejected.
    # TODO: Make magic like for inherit below, to drill into same-named
    # snapshots of datasets that are children of one that $snapshot is a
    # zfs snapshot of.
    my $recurse = shift; # May be not passed => undef

    # NOTE that some versions of zfs do not inherit values from same-named
    # snapshot of a parent dataset, but only from a "real" dataset higher
    # in the data hierarchy, so the "-s inherit" argument may be effectively
    # ignored by OS for the purposes of *such* inheritance. Reasonable modes
    # of sourcing properties include:
    #   0 = only local
    #   1 = local + inherit as defined by zfs
    #   2 = local + recurse into parent that has same snapname
    #   3 = local + inherit as defined by zfs + recurse into parent
    # See struct ZnapZend::InheritLevels for reusable definitions.
    my $inherit = shift; # May be not passed => undef => will make a new InheritLevels instance below

    # Limit the request to `zfs get` to only pick out certain properties
    # and save time not-processing stuff the caller will ignore?..
    my $propnames = shift; # May be not passed => undef
    $propnames = $self->filterPropertyNames($propnames); # Returns a string to pass into `zfs get`

    $self->zLog->debug("=== getSnapshotProperties():\n"
        . "\trecurse=" . Dumper($recurse)
        . "\tinherit=" . Dumper($inherit)
        . "\tsnapshot=" . Dumper($snapshot)
        . "\tpropnames=" . Dumper($propnames)
#        . "\tlowmemRecurse=" . $self->lowmemRecurse
        ) if $self->debug;

    if (!defined($recurse)) {
        $recurse = 0;
    }

    if (!defined($inherit)) {
        $inherit = ZnapZend::InheritLevels->new;
        $inherit->zfs_local(1);
    } else {
        # Data type check
        if ( ! ($inherit->isa('ZnapZend::InheritLevels')) ) {
            $self->zLog->warn("getSnapshotProperties(): inherit argument is not an instance of struct ZnapZend::InheritLevels");
            my $newInherit = ZnapZend::InheritLevels->new;
            if (!$newInherit->reset($inherit)) {
                # caller DID set something, so set a default... local_zfsinherit
                $newInherit->zfs_local(1);
                $newInherit->zfs_inherit(1);
            }
            $inherit = $newInherit;
        }
    }
    my $inhMode = $inherit->getInhMode();

    my %properties;
    my %propertiesInherited;
    my $propertyPrefix = $self->propertyPrefix;

    my @cmd = (@{$self->priv}, qw(zfs get -H));
    if ($recurse) {
        push (@cmd, qw(-r));
    }
    if ($inhMode ne '') {
        push (@cmd, qw(-s), $inhMode);
    }
    if ($self->zfsGetType) {
        push (@cmd, qw(-t snapshot));
    }
    push (@cmd, qw(-o), 'property,value,source', $propnames, $snapshot);

    print STDERR '# ' . join(' ', @cmd) . "\n" if $self->debug;
    open my $props, '-|', @cmd or Mojo::Exception->throw('ERROR: could not get zfs properties of ' . $snapshot);
    while (my $prop = <$props>){
        chomp $prop;
        my ($key, $value, $sourcetype, $tail) = $prop =~ /^\Q$propertyPrefix\E:(\S+)\s+(.+)\s+(local|inherited from |received|default|-)(.*)$/ or next;
        if ($inherit->zfs_inherit and $inherit->snapshot_recurse_parent and $sourcetype =~ /inherited from/) {
            # If we are not doing "snapshot_recurse_parent" then either it
            # is okay to put all values into one bucket initially, or we
            # run on a system where "zfs get" does the snapshot property
            # inheritance the way we need it to here, so manual iteration
            # is not needed (TODO: Make it a user selectable feature).
            # This also impacts the precedence of values set in a snapshot
            # or its recursed same-named snapshots of parent dataset(s)
            # over values that "zfs get" reports as "inherited" (lowest prio).
            # Note we should not have any hits here if zfs_inherit mode
            # is not enabled in the first place, so we filter by that too.
            $propertiesInherited{$key} = $value;
        } else {
            $properties{$key} = $value;
        }
    }
    my $numProps = keys %properties;

    if ($self->debug) {
        if ($numProps > 0) {
            $self->zLog->debug("=== getSnapshotProperties(): GOT '$inhMode' properties of $snapshot : " .Dumper(\%properties) );
        }
    }

    if ($inherit->snapshot_recurse_parent) {
        # For the context we have, inheriting means that we recursively go
        # up through parent datasets that have same-named snapshots as this
        # one, and check if these snapshots have locally defined properties.
        # The value defined nearest to current snapshot is most preferred,
        # so we do not check those "parent snapshots" for what they could
        # have inherited from "real datasets" => will recurse with mode "2".

        # TOTHINK: Is there a loophole for properties defined by some higher
        # level "real" datasets vs. redefinitions in nearer-level snapshots?
        # Perhaps we should first iterate for properties locally defined in
        # a same-named snapshot at some layer of the zfs tree, and only then
        # append what the current (top) target inherits into spots not yet
        # known?

        # First check if we SHOULD recurse, or if from this dataset we have
        # got all the data we were looking for? Probably it is only useful
        # for getting one named property, or if several are named at once
        # by code elsewhere, but still...

        if ( ($propnames ne 'all') && ($numProps > 0) ) {
            # Note that here we only check for our name-spaced properties!
            my @wantedPropnames = grep { /^$propertyPrefix:/ } split(',', $propnames);
            for (@wantedPropnames) {
                s/^$propertyPrefix:// ;
            }
            # we want to see uniq items, if someone listed same thing twice:
            my %seenPropnames = map{$_ => 0} @wantedPropnames;
            @wantedPropnames = keys %seenPropnames;

            $self->zLog->debug("=== getSnapshotProperties(): check wantedPropnames: " .
                Dumper(@wantedPropnames) . " vs collected properties: " .
                Dumper(keys %properties)
                ) if $self->debug;

            if (scalar(@wantedPropnames) == $numProps) {
                # We look for certain property names, and we have the same
                # amount of items in %properties hash, let's dig deeper...
                ###     `use v5.10.1;` or newer for ~~ smartmatch operator
                ### Still warns about experimental perl feature in 5.22...
                #if ($] >= 5.010001) {
                #    if (@wantedPropnames ~~ \%properties) {
                #        $inherit->reset('zfs_local');
                #    }
                #} else {
                    # Old ways...
                    my $uniqHits = 0;
                    for my $key (keys %properties) {
                        if (defined($seenPropnames{$key})) {
                            if ($seenPropnames{$key} == 0) {
                                $uniqHits++;
                            }
                            $seenPropnames{$key}++;
                        }
                    }
                    if ($uniqHits == $numProps) {
                        $inherit->reset('zfs_local');
                    }
                #}
            }
        }
        if (!$inherit->snapshot_recurse_parent) {
            $self->zLog->debug("=== getSnapshotProperties(): Stopping recursion after $snapshot, we have all the properties we needed") if $self->debug;
        }
    }

    if ($inherit->snapshot_recurse_parent) {
        my $parentSnapshot = $snapshot;
        $parentSnapshot =~ s/^(.*)\/[^\/]+(\@.*)$/$1$2/;
        #$self->zLog->debug("=== getSnapshotProperties(): consider iterating from $snapshot up to $parentSnapshot") if $self->debug;
        if ($parentSnapshot ne $snapshot) {
            # Check quietly
            if ($self->snapshotExists($parentSnapshot, 1)) {
                # Go up to root of the pool, without recursing into other children
                # of the parent datasets/snapshots, and without inheriting stuff
                # that is not locally defined properties of a parent (or its parent).
                my $inherit_local_recurseparent = ZnapZend::InheritLevels->new;
                $inherit_local_recurseparent->snapshot_recurse_parent(1);
                $inherit_local_recurseparent->zfs_local(1);
                my $parentProperties = $self->getSnapshotProperties($parentSnapshot, 0, $inherit_local_recurseparent, $propnames);

                my $numParentProps = keys %$parentProperties;
                if ($numParentProps > 0) {
                    # Merge hash arrays, use existing values as overrides in
                    # case of same-name conflict:
                    $self->zLog->debug("=== getSnapshotProperties(): Merging two property lists from '$parentSnapshot' and '$snapshot' :\n" .
                        "\t" . Dumper(\%$parentProperties) .
                        "\t" . Dumper(\%properties)
                        ) if $self->debug;
                    %properties = (%$parentProperties, %properties);
                    $self->zLog->debug("=== getSnapshotProperties(): Merging returned one property list : " .
                        Dumper(\%properties) ) if $self->debug;
                }
            } else {
                $self->zLog->debug("=== getSnapshotProperties(): Stopping recursion after $snapshot, a $parentSnapshot does not exist") if $self->debug;
            }
        } # else  Got to root, and it was inspected above
    }

    my $numPropertiesInherited = keys %propertiesInherited;
    if ($numPropertiesInherited > 0) {
        $self->zLog->debug("=== getSnapshotProperties(): Merging two property lists - collected from '$snapshot' and same-named snapshots of parent datasets, and what ZFS claims as inherited from ancestors :\n" .
            "\t" . Dumper(\%properties) .
            "\t" . Dumper(\%propertiesInherited)
            ) if $self->debug;
        # Inherited values have lower priority than those local to snapshot or its parents
        %properties = (%propertiesInherited, %properties);
        $self->zLog->debug("=== getSnapshotProperties(): Merging returned one property list : " .
            Dumper(\%properties) ) if $self->debug;
    }

    return \%properties;
}

sub setSnapshotProperties {
    my $self = shift;
    my $snapshot = shift;
    my $properties = shift;
    my $propertyPrefix = $self->propertyPrefix;

    return 0 if !$self->snapshotExists($snapshot);
    for my $prop (keys %$properties){
        my @cmd = (@{$self->priv}, qw(zfs set), "$propertyPrefix:$prop=$properties->{$prop}", $snapshot);
        print STDERR '# ' . ($self->noaction ? "WOULD # " : "" ) . join(' ', @cmd) . "\n" if $self->debug;
        system(@cmd)
            && Mojo::Exception->throw("ERROR: could not set property $prop on $snapshot") if !$self->noaction;
    }

    return 1;
}

sub deleteBackupDestination {
    my $self = shift;
    my $dataSet = shift;
    my $dst = $self->propertyPrefix . ':' . $_[0];

    return 0 if !$self->dataSetExists($dataSet);

    my @cmd = (@{$self->priv}, qw(zfs inherit), $dst, $dataSet);
    print STDERR '# ' . ($self->noaction ? "WOULD # " : "" ) . join(' ', @cmd) . "\n" if $self->debug;
    system(@cmd)
        && Mojo::Exception->throw("ERROR: could not reset property on $dataSet") if !$self->noaction;
    @cmd = (@{$self->priv}, qw(zfs inherit), $dst . '_plan', $dataSet);
    print STDERR '# ' . ($self->noaction ? "WOULD # " : "" ) . join(' ', @cmd) . "\n" if $self->debug;
    system(@cmd)
        && Mojo::Exception->throw("ERROR: could not reset property on $dataSet") if !$self->noaction;

    return 1;
}

sub fileExistsAndExec {
    my $self = shift;
    my $filePath = shift;
    my $remote;

    ($remote, $filePath) = $splitHostDataSet->($filePath);
    my @ssh1 = $self->$buildRemote($remote, [@{$self->priv}, qw(test -x), $filePath]);
    # Note: with restricted shell setup, users may be unable to run
    # fully qualified command names (with a slash) but may run what
    # they have in the PATH.
    my @ssh2 = $self->$buildRemote($remote, [@{$self->priv}, qw(command -v), $filePath]);

    print STDERR '# ' . join(' ', @ssh1) . " || " . join(' ', @ssh2) . "\n" if $self->debug;
    # Tricks to hide output of `command -v` from perl stdout:
    if (!system(@ssh1)) {
        return 1;
    }

    my $ssh2out = `@ssh2`;
    if ($? == 0 && defined $ssh2out && $ssh2out ne "") {
        if ($filePath =~ /\//) {
            # Nudge the users to verify their config:
            print STDERR "WARNING: Could not 'test' a qualified executable file path '" . $filePath . "' but confirmed it with 'command -v' - if you use a restricted shell, use basename and PATH\n";
        } else {
            # Only show at debug/troubleshooting, as this is sort of expected
            print STDERR "WARNING: Only found executable file basename '" . $filePath . "' with 'command -v': " . $ssh2out . "\n" if $self->debug;
        }
        return 1;
    }

    # Neither attempt found the command:
    return 0;
}

sub listPools {
    my $self = shift;
    my $remote = shift;

    my @ssh = $self->$buildRemote($remote, [@{$self->priv}, qw(zpool list -H -o name)]);

    print STDERR '# ' . join(' ', @ssh) . "\n" if $self->debug;
    open my $zPools, '-|', @ssh
        or Mojo::Exception->throw('ERROR: cannot get zpools' . ($remote ? " on $remote" : ''));

    my @zPools = <$zPools>;
    chomp(@zPools);

    return \@zPools;
}

sub startScrub {
    my $self = shift;
    #zpool is second argument

    return $self->$scrubZpool(1, @_);
}

sub stopScrub {
    my $self = shift;
    #zpool is second argument

    return $self->$scrubZpool(0, @_);
}

sub zpoolStatus {
    my $self = shift;
    my $zpool = shift;
    my $remote;

    ($remote, $zpool) = $splitHostDataSet->($zpool);
    my @ssh = $self->$buildRemote($remote,
        [@{$self->priv}, qw(env LC_MESSAGES=C LC_DATE=C zpool status -v), $zpool]);

    print STDERR '# ' . join(' ', @ssh) . "\n" if $self->debug;
    open my $zpoolStatus, '-|', @ssh or Mojo::Exception->throw("ERROR: cannot get status of $zpool");

    my @status = <$zpoolStatus>;
    chomp(@status);

    return \@status;
}

sub scrubActive {
    my $self = shift;
    #zpool is second argument

    my $scrubProgress = $self->scrubInProgress;

    return grep { /$scrubProgress/ } @{$self->zpoolStatus(@_)};
}

sub usedBySnapshots {
    my $self = shift;
    my $dataSet = shift;
    my $remote;

    return 0 if !$dataSet;

    ($remote, $dataSet) = $splitHostDataSet->($dataSet);
    my @ssh = $self->$buildRemote($remote,
        [@{$self->priv}, qw(zfs get -H -o value usedbysnapshots), $dataSet]);

    print STDERR '# ' . join(' ', @ssh) . "\n" if $self->debug;
    open my $prop, '-|', @ssh
        or Mojo::Exception->throw("ERROR: cannot get usedbysnapshot property of $dataSet");

    my $usedBySnap = <$prop>;
    chomp $usedBySnap if $usedBySnap;

    return $usedBySnap // 0;
}

1;

__END__

=head1 NAME

ZnapZend::ZFS - zfs control object

=head1 SYNOPSIS

use ZnapZend::ZFS;
...
my $zfs = ZnapZend::ZFS->new(debug=>0, noaction=>0);
...

=head1 DESCRIPTION

this object makes zfs snapshot functionality easier to use

=head1 ATTRIBUTES

=head2 debug

print debug information to STDERR

=head2 noaction

do a dry run. no changes to the filesystem will be performed

=head2 nodestroy

runs does all changes to the filesystem *except* destroy

=head1 METHODS

=head2 dataSetExists

checks if the dataset exists on localhost or a remote host

=head2 snapshotExists

checks if the snapshot exists on localhost or a remote host

=head2 createDataSet

creates a dataset on localhost or a remote host

=head2 listDataSets

lists datasets on (remote-)host

=head2 listSnapshots

returns a list of all snapshots of the dataset

=head2 extractSnapshotNames

returns a list of all snapnames (tags after the "@" character) extracted
from provided array of "dataset@snapshot" values

=head2 listSubDataSets

returns a list of all subdataset including the dataset itself

=head2 createSnapshot

creates a snapshot on localhost or a remote host, optionally recursively

=head2 destroySnapshots

destroys a single snapshot or a list of snapshots on localhost or a remote host, optionally recursively

=head2 lastAndCommonSnapshots

lists the last snapshot on source and the last common snapshot an source and destination and the number of snapshots found on the destination host

=head2 mostRecentCommonSnapshot

gets the name of the most recent common snapshot between source and destination, first by trying to get the actual snapshots, then by checking the dst_*_synced property on each source snapshot if the destination is offline

=head2 sendRecvSnapshots

sends snapshots to a different destination on localhost or a remote host

=head2 getDataSetProperties

gets dataset (filesystem, volume) properties name-spaced with propertyPrefix

=head2 setDataSetProperties

sets dataset (filesystem, volume) properties name-spaced with propertyPrefix

=head2 deleteDataSetProperties

deletes dataset (filesystem, volume) properties name-spaced with propertyPrefix
by inheriting the value from parent (or un-defining the property if no parent
has it)

=head2 getSnapshotProperties

gets snapshot properties name-spaced with propertyPrefix

=head2 setSnapshotProperties

sets snapshot properties name-spaced with propertyPrefix

=head2 deleteBackupDestination

remove a backup destination from a backup plan

=head2 fileExistsAndExec

checks if a file exists and has the executable flag set on localhost or a remote host

=head2 listPools

lists zpools on localhost or a remote host

=head2 startScrub

starts scrub on a zpool

=head2 stopScrub

stops scrub on a zpool

=head2 zpoolStatus

returns status info of a zpool

=head2 scrubActive

returns whether scrub is active on zpool or not

=head2 usedBySnapshots

returns the amount of storage space used by snapshots of a specific dataset

=head1 COPYRIGHT

Copyright (c) 2014 by OETIKER+PARTNER AG. All rights reserved.

=head1 LICENSE

This program is free software: you can redistribute it and/or modify it
under the terms of the GNU General Public License as published by the Free
Software Foundation, either version 3 of the License, or (at your option)
any later version.

This program is distributed in the hope that it will be useful, but WITHOUT
ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
FITNESS FOR A PARTICULAR PURPOSE. See the GNU General Public License for
more details.

You should have received a copy of the GNU General Public License along with
this program. If not, see L<http://www.gnu.org/licenses/>.

=head1 AUTHOR

S<Tobias Oetiker E<lt>tobi@oetiker.chE<gt>>,
S<Dominik Hassler E<lt>hadfl@cpan.orgE<gt>>

=head1 HISTORY

 2014-06-29 had Flexible snapshot time format
 2014-06-10 had localtime implementation
 2014-06-02 had zpool functionality added
 2014-06-01 had Multi destination backup
 2014-05-30 had Initial Version

=cut
