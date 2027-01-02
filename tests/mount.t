#!/usr/bin/perl

# Tests of backuppc-fusefs.pl with a real mount. A set of generated sample backups is mounted in a
# temporary directory, and accessed with standard tools. The tests are skipped if FUSE is not
# available.
#
# Usage: prove tests/

use strict;
use warnings;

use Cwd qw(abs_path);
use Errno qw(EIO EROFS);
use Fcntl qw(:mode);
use File::Temp qw(tempdir);
use FindBin;
use POSIX ();
use Test::More;
use Time::HiRes qw(sleep);

use lib "$FindBin::Bin/lib";

BEGIN {
    plan(skip_all => 'the BackupPC libraries are not available')
      if ( !eval { require SampleBackups; 1 } );
    plan(skip_all => 'the Perl module Fuse is not available') if ( !eval { require Fuse; 1 } );
    plan(skip_all => '/dev/fuse is not accessible') if ( !-r '/dev/fuse' || !-w _ );
    plan(skip_all => 'fusermount is not available')
      if ( !grep { -x "$_/fusermount" } split(/:/, $ENV{PATH}) );
}

my $Script = "$FindBin::Bin/../backuppc-fusefs.pl";
my $Top    = SampleBackups::create();
my $Bpc    = SampleBackups::library($Top);
my $Mount  = tempdir('backuppc-fusefs-mount-XXXXXX', TMPDIR => 1, CLEANUP => 1);
my $Copy   = tempdir('backuppc-fusefs-copy-XXXXXX',  TMPDIR => 1, CLEANUP => 1);
my $Data   = "$Mount/latest/alpha/home";
my $Child;    # process ID of the program

#------------------------------------------------------------------------------------------
# Sample data
#------------------------------------------------------------------------------------------

my $Text   = SampleBackups::long_text();
my $Linked = SampleBackups::file("linked\n", nlinks => 2, inode => 7);
my $Short  = SampleBackups::file("short\n$Text");

SampleBackups::store($Bpc, 'alpha', 0, {
    ''   => {'' => {home => SampleBackups::directory()}},
    home => {
        ''     => {
            data  => SampleBackups::directory(mode => oct('750')),
            short => $Short,
        },
        '/data' => {
            large => SampleBackups::file($Text, mode => oct('640')),
            empty => SampleBackups::file(''),
            link  => SampleBackups::symlink_to('large'),
            one   => {%$Linked},
            two   => {%$Linked},
            "a b\n\x{c3}\x{a9}" => SampleBackups::file("special name\n"),
        },
    },
});
SampleBackups::store_inode('alpha', 0, 7, $Linked);
SampleBackups::backups($Bpc, 'alpha', {num => 0});
{
    open(my $hosts, '>>', "$Top/conf/hosts") or die("Can't change the list of hosts: $!\n");
    print $hosts "growing 0 test\nreplaced 0 test\n";
    close($hosts) or die("Can't change the list of hosts: $!\n");
}

# Store the backup of host "replaced".
sub store_replaced
{
    my($text, $time) = @_;

    unlink(glob("$Top/pc/replaced/0/fhome/attrib*"));
    SampleBackups::store($Bpc, 'replaced', 0, {
        ''   => {'' => {home => SampleBackups::directory()}},
        home => {'' => {notes => SampleBackups::file($text)}},
    });
    SampleBackups::backups($Bpc, 'replaced', {num => 0, type => 'partial', endTime => $time});
    return;
}
store_replaced("AAAA\n", 1_700_000_100);

SampleBackups::store($Bpc, 'growing', 0, {
    ''   => {'' => {home => SampleBackups::directory()}},
    home => {'' => {map { $_ => SampleBackups::file("short\n") } qw(cat cp tar rsync)}},
});
SampleBackups::backups($Bpc, 'growing', {num => 0, type => 'partial'});
{
    my $file = SampleBackups::pool_file($Bpc, $Short);
    chmod(oct('644'), $file) or die("Can't change the mode of $file: $!\n");
    truncate($file, int((-s $file) / 2)) or die("Can't truncate $file: $!\n");
}

#------------------------------------------------------------------------------------------
# Mounting
#------------------------------------------------------------------------------------------

sub is_mounted { return SampleBackups::is_mounted($Mount) }
sub wait_until { return SampleBackups::wait_until(@_) }

# Mount the sample data by a child process that remains in the foreground. Its messages are written
# to a file, or to the specified handle.
sub mount_samples
{
    my($output) = @_;

    $Child = fork() // die("Can't fork: $!\n");
    if ( !$Child ) {
        $output ? open(STDERR, '>&', $output) : open(STDERR, '>', "$Top/log/messages");
        exec($^X, $Script, '-f', '-o', 'no_default_permissions', '--topdir', $Top,
            '--config-dir', "$Top/conf", $Mount) or POSIX::_exit(1);
    }
    return wait_until(\&is_mounted);
}

# Return true if the child process ends, and clear its process ID.
sub has_ended
{
    return 0 if ( !wait_until(sub { waitpid($Child, 1) == $Child }) );    # 1: WNOHANG
    undef($Child);
    return 1;
}

# Remove the mount if a test fails.
END {
    my $status = $?;
    if ( $Child ) {
        system('fusermount', '-u', '-z', $Mount);
        kill('KILL', $Child) if ( !has_ended() );
    }
    $? = $status;
}

sub read_file
{
    my($file) = @_;

    open(my $fh, '<', $file) or return "error $!";
    local $/;
    return scalar(<$fh>);
}

#------------------------------------------------------------------------------------------
# Tests
#------------------------------------------------------------------------------------------

subtest 'invalid mount option' => sub {
    my $command = "$^X '$Script' --topdir '$Top' --config-dir '$Top/conf' -o invalid";
    foreach my $option ( '-f', '--no-foreground' ) {
        isnt(system("$command $option '$Mount' >/dev/null 2>&1"), 0, "exit status, $option");
        ok(!is_mounted(), 'not mounted');
    }
};

mount_samples() or BAIL_OUT('the sample data cannot be mounted: ' . read_file("$Top/log/messages"));

# The kernel resolves the symlinks, whose targets are relative.
subtest 'access to a backup' => sub {
    my $all   = abs_path("$Mount/all/alpha");
    my $date  = readlink("$Mount/all-by-time/alpha/latest");
    my @names = ($date, 'latest', 'oldest');
    foreach my $path (
        qw(all/alpha/latest all/alpha/oldest latest/alpha oldest/alpha),
        map { "all-by-time/alpha/$_" } @names
    ) {
        is(abs_path("$Mount/$path"), "$all/0", $path);
    }
    foreach my $list ( qw(versions versions-metadata) ) {
        is(abs_path("$Mount/$list/alpha/home/data/large/$date"), "$all/0/home/data/large", $list);
    }
};

subtest 'copy' => sub {
    is(system('cp', '-a', "$Data/data", $Copy), 0, 'cp -a');
    my $copy = "$Copy/data";
    ok(read_file("$copy/large") eq $Text, 'contents');
    is(system('diff', '-r', "$Data/data", $copy), 0, 'diff -r');
    is((stat($copy))[2], S_IFDIR | oct('750'), 'permissions of the directory');
    my @large = stat("$copy/large");
    is($large[2], S_IFREG | oct('640'), 'permissions of a file');
    is($large[9], 1_600_000_000,        'modification time');
    is(readlink("$copy/link"), 'large', 'symlink');
    is(-s "$copy/empty", 0,             'empty file');
    my($one, $two) = map { [stat("$copy/$_")] } qw(one two);
    is($one->[1], $two->[1], 'hardlink');
    is($one->[3], 2,         'link count');
};

subtest 'restore with rsync' => sub {
    plan(skip_all => 'rsync is not available')
      if ( !grep { -x "$_/rsync" } split(/:/, $ENV{PATH}) );
    my $target  = "$Copy/restore";
    my @command = ('rsync', '-aHAX', '--no-owner', '--no-group', '--itemize-changes');

    # If SELinux is active, rsync cannot remove the label from the restored files. Versions before
    # 3.2.3 do not support this option or terminate with an error.
    my($major, $minor, $patch) = `rsync --version` =~ /version v?(\d+)\.(\d+)\.(\d+)/
      or die("Can't determine the version of rsync\n");
    push(@command, '--filter=-x security.selinux')
      if ( $major * 10_000 + $minor * 100 + $patch >= 30_203 );

    my $restore = sub {
        open(my $rsync, '-|', @command, @_, "$Data/data/", "$target/")
          or die("Can't run rsync: $!\n");
        my @changes = <$rsync>;
        ok(close($rsync), join(' ', 'rsync', @_));
        return @changes;
    };
    mkdir($target) or die("Can't create $target: $!\n");
    ok(scalar($restore->('-n')), 'preview');
    ok(!-e "$target/large",      'nothing changed by the preview');
    $restore->('--exclude=empty');
    ok(read_file("$target/large") eq $Text, 'contents');
    ok(!-e "$target/empty",                 'excluded file');
    is((stat("$target/one"))[1], (stat("$target/two"))[1], 'hardlink');
    is(scalar($restore->('--exclude=empty')), 0, 'unchanged files are skipped');

    SampleBackups::write_text("$target/large", 'changed');
    $restore->('--backup', '--suffix=.before-restore');
    ok(read_file("$target/large") eq $Text,             'restored');
    is(read_file("$target/large.before-restore"), 'changed', 'replaced file retained');
};

subtest 'search' => sub {
    open(my $find, '-|', 'find', "$Data/data", '-type', 'f', '-print0')
      or die("Can't run find: $!\n");
    my @names = do { local $/ = "\0"; <$find> };
    is(scalar(@names), 5, 'find');
    ok(close($find), 'without errors');
    chomp(my $size = `du -sb --apparent-size "$Data/data"`);
    ok($size =~ /^(\d+)/ && $1 > length($Text), 'du');
};

# The kernel caches the size of a file, and applications read the file only up to this size.
subtest 'file that grows during a backup' => sub {
    my $store = sub {
        my($text, %backup) = @_;
        SampleBackups::store($Bpc, 'growing', 0, {
            ''   => {'' => {home => SampleBackups::directory()}},
            home => {'' => {map { $_ => SampleBackups::file($text) } qw(cat cp tar rsync)}},
        });
        SampleBackups::backups($Bpc, 'growing', {num => 0, %backup});
    };
    my $home = "$Mount/all/growing/0/home";
    my $long = "long text\n" x 1000;
    is(-s "$home/$_", 6, "$_, size before the change") foreach ( qw(cat cp tar rsync) );
    unlink(glob("$Top/pc/growing/0/fhome/attrib*")) or die("Can't remove the attributes: $!\n");
    $store->($long, type => 'partial', endTime => 1_700_009_999);
    sleep(2.1);    # the list of backups is checked once per second

    ok(`cat '$home/cat'` eq $long, 'cat');
    system('cp', "$home/cp", "$Copy/grown");
    ok(read_file("$Copy/grown") eq $long, 'cp');
    ok(`tar -C '$home' -cf - tar | tar -xOf -` eq $long, 'tar');
    SKIP: {
        skip('rsync is not available', 1) if ( !grep { -x "$_/rsync" } split(/:/, $ENV{PATH}) );
        system('rsync', '-a', '--no-owner', '--no-group', "$home/rsync", "$Copy/synchronized");
        ok(read_file("$Copy/synchronized") eq $long, 'rsync');
    }
};

# The backup is replaced, but the size and modification time of the file are the same.
subtest 'file with other contents of the same size' => sub {
    my $file = "$Mount/all/replaced/0/home/notes";
    is(read_file($file), "AAAA\n", 'previous contents');
    store_replaced("BBBB\n", 1_700_009_999);
    sleep(2.1);
    is(read_file($file), "BBBB\n", 'new contents');
};

subtest 'damaged file' => sub {
    open(my $fh, '<', "$Data/short") or die("Can't open the damaged file: $!\n");
    my($status, $data);
    1 while ( $status = sysread($fh, $data, 65536) );
    is($! + 0, EIO, 'I/O error') if ( !defined($status) );
    ok(!defined($status), 'reading fails');
    isnt(system("cp '$Data/short' '$Copy' 2>/dev/null"), 0, 'cp reports the error');
    ok(read_file("$Data/data/large") eq $Text, 'other files remain accessible');
};

subtest 'read-only' => sub {
    foreach my $case (
        ['create a file' => sub { open(my $fh, '>', "$Data/new") }],
        ['remove a file' => sub { unlink("$Data/short") }],
        ['permissions'   => sub { chmod(oct('777'), "$Data/short") }],
        ['rename a file' => sub { rename("$Data/short", "$Data/new") }],
        ['directory'     => sub { mkdir("$Data/new") }],
    ) {
        my($name, $change) = @$case;
        ok(!$change->() && $! == EROFS, $name);
    }
};

subtest 'signals' => sub {
    foreach my $signal ( qw(INT TERM HUP QUIT) ) {
        ok($Child || mount_samples(), "mounted before SIG$signal");
        kill($signal, $Child) for ( 1, 2 );
        ok(has_ended(), 'the program ends');
        ok(!is_mounted(), 'the filesystem is unmounted');
    }
    ok(mount_samples(), 'mounted');
    open(my $fh, '<', "$Data/data/large") or die("Can't open a file: $!\n");
    kill('TERM', $Child);
    ok(wait_until(sub { !is_mounted() }), 'unmounted although a file is open');
    close($fh);
    ok(has_ended(), 'the program ends when the file is closed');

    # The filesystem is mounted by another process after the program has unmounted it.
    ok(mount_samples(), 'mounted');
    open($fh, '<', "$Data/data/large") or die("Can't open a file: $!\n");
    my $previous = $Child;
    kill('TERM', $previous);
    ok(wait_until(sub { !is_mounted() }), 'unmounted although a file is open');
    ok(mount_samples(), 'mounted again');
    kill('TERM', $previous);
    sleep(0.5);    # sufficient for an unmount
    close($fh);
    ok(wait_until(sub { waitpid($previous, 1) == $previous }), 'the first program ends');
    ok(is_mounted(), 'the second mount is not affected');
    kill('TERM', $Child);
    ok(has_ended() && !is_mounted(), 'unmounted');
};

# Return the process ID of the server, which is a child process of the program.
sub server
{
    my $id;
    wait_until(sub { ($id) = grep { parent($_) == $Child } programs() });
    return $id;
}

# Return the process ID of the parent of a process, or 0 if the process does not exist.
sub parent
{
    my($id) = @_;

    return (read_file("/proc/$id/stat") // '') =~ /^\d+ \(.*\) \S (\d+)/s ? $1 : 0;
}

subtest 'signals while the filesystem is in use' => sub {
    foreach my $round ( 1 .. 3 ) {
        ok(mount_samples(), 'mounted');
        my $server = server();
        my $reader = fork() // die("Can't fork: $!\n");
        if ( !$reader ) {
            open($_, '>', '/dev/null') foreach ( *STDOUT, *STDERR );
            exec('find', "$Mount/all", '-printf', '%s', '-exec', 'cat', '{}', ';')
              or POSIX::_exit(1);
        }
        sleep(0.1 * $round);
        foreach ( 1 .. 100 ) {
            kill($_, $server, $Child) foreach ( qw(TERM HUP INT) );
        }
        waitpid($reader, 0);
        ok(wait_until(sub { waitpid($Child, 1) == $Child }), 'the program ends');
        is($?, 0, 'exit status');
        undef($Child);
        ok(!is_mounted(), 'unmounted');
    }
};

subtest 'signal before the filesystem is mounted' => sub {
    foreach my $delay ( map { 0.02 * $_ } 1 .. 10 ) {
        $Child = fork() // die("Can't fork: $!\n");
        if ( !$Child ) {
            open(STDERR, '>', '/dev/null');
            exec($^X, $Script, '-f', '-o', 'no_default_permissions', '--topdir', $Top,
                '--config-dir', "$Top/conf", $Mount) or POSIX::_exit(1);
        }
        sleep($delay);
        kill('TERM', $Child);
        ok(has_ended() && !is_mounted(), "after $delay seconds");
    }
};

subtest 'server terminated' => sub {
    ok(mount_samples(), 'mounted');
    my $server = server() or return fail('server');
    kill('KILL', $server);
    ok(wait_until(sub { waitpid($Child, 1) == $Child }), 'the program ends');
    is($? >> 8, 1, 'exit status');
    undef($Child);
    ok(!is_mounted(), 'unmounted');
};

subtest 'messages cannot be delivered' => sub {
    pipe(my $reader, my $writer) or die("Can't create a pipe: $!\n");
    ok(mount_samples($writer), 'mounted');
    close($_) foreach ( $reader, $writer );
    isnt(system("cat '$Data/short' >/dev/null 2>&1"), 0, 'reading a damaged file fails');
    ok(-d "$Data/data", 'the filesystem remains accessible');
    kill('TERM', $Child);
    ok(has_ended() && !is_mounted(), 'unmounted');
};

# Return the process IDs of the programs that use the mount point of this test.
sub programs
{
    return grep { (read_file("/proc/$_/cmdline") // '') =~ /backuppc-fusefs\.pl.*\0\Q$Mount\E\0/s }
      map { m{(\d+)$} } glob('/proc/[0-9]*');
}

subtest 'background' => sub {
    my @options = ('-o', 'no_default_permissions', '--topdir', $Top, '--config-dir', "$Top/conf");
    is(system($^X, $Script, @options, $Mount), 0, 'exit status');
    ok(is_mounted(), 'mounted when the original process ends');
    my @found = programs();
    is(scalar(@found), 2, 'program and server');
    ($Child) = grep { my $id = $_; grep { parent($_) == $id } @found } @found;
    is(readlink("/proc/$_/cwd"), '/', 'working directory') foreach ( @found );
    foreach my $stream ( 0 .. 2 ) {
        is(readlink("/proc/$_/fd/$stream"), '/dev/null', "standard stream $stream")
          foreach ( @found );
    }
    kill('TERM', $Child);
    ok(wait_until(sub { !programs() }) && !is_mounted(), 'unmounted');
    undef($Child);
};

subtest 'original process terminated during the start' => sub {
    my @options = ('-o', 'no_default_permissions', '--topdir', $Top, '--config-dir', "$Top/conf");
    foreach my $delay ( map { 0.02 * $_ } 1 .. 10 ) {
        my $original = fork() // die("Can't fork: $!\n");
        if ( !$original ) {
            open(STDERR, '>', '/dev/null');
            exec($^X, $Script, @options, $Mount) or POSIX::_exit(1);
        }
        sleep($delay);
        kill('INT', $original);
        waitpid($original, 0);

        # The exit status is 0 if the filesystem was mounted before the signal was received.
        if ( $? == 0 ) {
            sleep(0.5);
            system('fusermount', '-u', $Mount) if ( is_mounted() );
        }
        ok(wait_until(sub { !programs() }) && !is_mounted(), "after $delay seconds");
    }
};

# Only one command is available. It is imitated, because umount requires root.
subtest 'unmount without fusermount' => sub {
    # Some packages of BackupPC always use the configuration of the system. If it sets the search
    # path, the program does not find the commands of this test.
    {
        local $ENV{PATH} = $Copy;
        my $new = 'BackupPC::Lib->new(@ARGV, 1); print $ENV{PATH}';
        my @lib = map { "-I$_" } @INC;
        open(my $fh, '-|', $^X, @lib, '-MBackupPC::Lib', '-e', $new, $Top, '', "$Top/conf")
          or die("Can't run Perl: $!\n");
        plan(skip_all => 'the search path is set by the BackupPC configuration of the system')
          if ( <$fh> ne $Copy );
    }

    my($fusermount) = grep { -x } map { "$_/fusermount" } split(/:/, $ENV{PATH});
    foreach my $command ( qw(fusermount3 umount) ) {
        my $dir = "$Copy/only-$command";
        mkdir($dir) or die("Can't create $dir: $!\n");
        SampleBackups::write_text("$dir/$command",
            "#!/bin/sh\necho \"\$*\" > '$dir/arguments'\nexec '$fusermount' -u -z '$Mount'\n");
        chmod(oct('755'), "$dir/$command") or die("Can't change the mode of $command: $!\n");
        {
            local $ENV{PATH} = $dir;
            ok(mount_samples(), "mounted, only $command is available");
        }
        kill('TERM', $Child);
        ok(has_ended() && !is_mounted(), 'unmounted');
        my $options = $command eq 'umount' ? '-l' : '-u -z';
        is(read_file("$dir/arguments"), "$options $Mount\n", 'arguments');
    }
};

done_testing();
