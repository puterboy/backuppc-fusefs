#!/usr/bin/perl

# Tests for backuppc-fusefs.pl. The FUSE callbacks are called directly on a set of generated
# sample backups, so neither a mount nor an existing BackupPC server is required.
#
# Usage: prove tests/

use strict;
use warnings;

use Digest::MD5 qw(md5_hex);
use Errno qw(EACCES EBUSY EIO EMFILE ENODATA ENOENT EROFS ESTALE);
use Fcntl qw(:mode);
use File::Find qw(finddepth);
use File::Path qw(remove_tree);
use FindBin;
use POSIX qw(strftime);
use Test::More;
use Time::HiRes qw(sleep);

use lib "$FindBin::Bin/lib";

BEGIN {
    plan(skip_all => 'the BackupPC libraries are not available')
      if ( !eval { require SampleBackups; BackupPC::XS->import(':all'); 1 } );
}

# Replacement for the Fuse module, which stores the callbacks instead of mounting.
my %Fuse;
{
    no warnings 'once';
    $INC{'Fuse.pm'} = __FILE__;
    *Fuse::main = sub { %Fuse = @_; return };
}

# The program checks for changes once per second. Advance its clock instead of waiting.
my $Elapsed;
BEGIN {
    $Elapsed = 0;
    *CORE::GLOBAL::time = sub () { return CORE::time() + $Elapsed };    # parsed like time()
}
sub next_check { $Elapsed += 2; return }

# Replace the users of the system, and count the queries.
my %Queries;
BEGIN {
    *CORE::GLOBAL::getpwnam = sub {
        my($name) = @_;
        $Queries{$name}++;
        return $name eq 'known' ? 2001 : undef;
    };
    *CORE::GLOBAL::getgrnam = sub { return $_[0] eq 'known' ? 3001 : undef };
}

my $Script = "$FindBin::Bin/../backuppc-fusefs.pl";
my $Top   = SampleBackups::create();
my $Hosts = 'alpha changing damaged empty locked old overlap special unfinished';    # not "hidden"
my $Bpc   = SampleBackups::library($Top);

# Return the contents of a file.
sub read_text
{
    my($file) = @_;

    open(my $fh, '<:raw', $file) or die("Can't read $file: $!\n");
    local $/;
    return scalar(<$fh>);
}

# Add a line to the list of hosts. The program then discards all cached directories.
sub extend_hosts
{
    my($line) = @_;

    SampleBackups::write_text("$Top/conf/hosts", read_text("$Top/conf/hosts") . "$line\n");
    next_check();
    return;
}
sub add_host { return extend_hosts("$_[0] 0 test") }
sub discard_cache { return extend_hosts('') }

#------------------------------------------------------------------------------------------
# Sample data
#
#   0   full      Shares "/" and "/boot/firmware"
#   1   full      Share "home", as in the following backups
#   2   incr      Stored as differences from backup 3
#   3   full      Latest completed backup
#   4   partial
#------------------------------------------------------------------------------------------

my %Dir    = (etc => SampleBackups::directory(), boot => SampleBackups::directory());
my $Linked = SampleBackups::file("linked\n", nlinks => 2, inode => 7);

SampleBackups::store($Bpc, 'alpha', 0, {
    ''  => {'' => {
        '/'              => SampleBackups::directory(),
        '/boot/firmware' => SampleBackups::directory(
            mode => oct('700'), uid => 0, gid => 5, mtime => 1_500_000_000),
    }},
    '/' => {
        ''      => {%Dir},
        '/etc'  => {
            fstab   => SampleBackups::file("version 1\n"),
            gone    => SampleBackups::file("deleted later\n"),
            empty   => SampleBackups::file(''),
            link    => SampleBackups::symlink_to('/etc/fstab'),
            inner   => SampleBackups::symlink_to('/boot/../boot/firmware/config'),
            sibling => SampleBackups::symlink_to('../boot/kernel'),
            above   => SampleBackups::symlink_to('/../.././etc/fstab'),
            outside => SampleBackups::symlink_to('/tmp/../../boot/../../etc/fstab'),
            tty     => SampleBackups::device('4,300'),
            one     => {%$Linked},
            two     => {%$Linked},
            'a b%c' => SampleBackups::file("special name\n"),
        },
        '/boot' => {
            kernel   => SampleBackups::file("kernel\n"),
            firmware => SampleBackups::directory(),
        },
    },
    '/boot/firmware' => {'' => {config => SampleBackups::file("firmware\n")}},
});
SampleBackups::store_inode('alpha', 0, 7, $Linked);

SampleBackups::store($Bpc, 'alpha', $_->[0], {
    ''   => {'' => {home => SampleBackups::directory()}},
    home => {'' => $_->[1]},
}) foreach (
    [1, {notes => SampleBackups::file("one\n")}],
    [3, {notes => SampleBackups::file("three\n"), new => SampleBackups::file("new\n")}],
    [4, {notes => SampleBackups::file("four\n")}],
);
SampleBackups::store($Bpc, 'alpha', 2, {
    home => {'' => {notes => SampleBackups::file("one\n"), new => SampleBackups::deleted()}},
});

my @Backups = (
    {num => 0}, {num => 1},
    {num => 2, type => 'incr', noFill => 1, level => 1},
    {num => 3}, {num => 4, type => 'partial'},
);
SampleBackups::backups($Bpc, 'alpha', @Backups);

# Host "damaged": the list of shares is missing from backups 1 and 2. Backup 3 is empty.
SampleBackups::store($Bpc, 'damaged', $_, {
    ''   => {'' => {home => SampleBackups::directory()}},
    home => {'' => {notes => SampleBackups::file("notes $_\n")}},
}) foreach ( 0, 2 );
unlink(glob("$Top/pc/damaged/2/attrib*")) or die("Can't remove the list of shares: $!\n");
mkdir("$Top/pc/damaged/$_") or die("Can't create backup $_: $!\n") foreach ( 1, 3 );
SampleBackups::backups(
    $Bpc, 'damaged',
    {num => 0}, {num => 1, type => 'incr', noFill => 1, level => 1}, {num => 2}, {num => 3},
);

SampleBackups::store($Bpc, 'unfinished', 0, {'' => {'' => {home => SampleBackups::directory()}}});
SampleBackups::backups($Bpc, 'unfinished', {num => 0, type => 'partial'});

# Host "special": two backups with the same start time, and directories with various defects.
my $Data = "$Top/pc/special";
my $Checksum = SampleBackups::file("wrong checksum\n");
my %Long = map { $_ => SampleBackups::file("$_\n" . SampleBackups::long_text()) }
  qw(intact short corrupt);
my %Links = map { $_ => SampleBackups::symlink_to($_) } qw(emptied replaced target);
my $Device = SampleBackups::device('5,77');
my $Acl = "user::rw-\nuser:any:r--:1234\ngroup::r--\nmask::r--\nother::---";
SampleBackups::store($Bpc, 'special', $_, {
    ''   => {'' => {home => SampleBackups::directory()}},
    home => {
        '' => {
            (map { $_ => SampleBackups::directory() }
                  qw(blank compressed damaged incomplete invalid private)),
            %Long, %Links,
            device => $Device,
            notes  => SampleBackups::file("notes $_\n"),
            absent => SampleBackups::file('', size => 5),
            acl    => SampleBackups::file("acl\n", xattr => {'user.gtar.%aacl' => $Acl}),
            linked   => SampleBackups::file("$_\n", nlinks => 2, inode => 7),
            lost     => SampleBackups::file('', nlinks => 2, inode => 70_000),
            checksum => $Checksum,
            longer   => SampleBackups::file("longer than recorded\n", size => 6),
            zero     => SampleBackups::file("not empty\n", size => 0),
            late     => SampleBackups::file("late\n", mtime => 2**32 + 7),
            labeled  => SampleBackups::file("labeled\n",
                xattr => {'user.backuppc.md5' => 'stored', 'security.selinux' => 'label'}),
        },
        '/damaged'        => {notes => SampleBackups::file("damaged $_\n")},
        '/invalid'        => {notes => SampleBackups::file("invalid $_\n")},
        '/private'        => {notes => SampleBackups::file("private $_\n")},
        '/incomplete/sub' => {notes => SampleBackups::file("notes\n")},
    },
}) foreach ( 0, 1 );
SampleBackups::store_inode('special', $_, 7, SampleBackups::file("$_\n", nlinks => 2, inode => 7))
  foreach ( 0, 1 );

# An empty attrib file of an earlier version of BackupPC, without and with compression
mkdir("$Data/1/fhome/f$_") or die("Can't create $_: $!\n") foreach ( qw(blank compressed) );
SampleBackups::write_text("$Data/1/fhome/fblank/attrib", '');
{
    my $file = "$Data/1/fhome/fcompressed/attrib";
    my $zio  = BackupPC::XS::FileZIO::open($file, 1, SampleBackups::COMPRESS);
    $zio->write(\'');
    $zio->close();
}

# Remove the contents of the attrib file of directory "damaged" in backup 1 from the pool.
{
    my($attrib) = glob("$Data/1/fhome/fdamaged/attrib*");
    my($digest) = $attrib =~ /_([0-9a-f]+)$/ or die("Unexpected format of $attrib\n");
    unlink($Bpc->MD52Path(pack('H*', $digest), SampleBackups::COMPRESS))
      or die("Can't remove the attributes from the pool: $!\n");
}

# Replace the attributes of directory "invalid" in backup 1 by data that cannot be decompressed.
{
    my($attrib) = glob("$Data/1/fhome/finvalid/attrib*");
    my($digest) = $attrib =~ /_([0-9a-f]+)$/ or die("Unexpected format of $attrib\n");
    my $file = $Bpc->MD52Path(pack('H*', $digest), SampleBackups::COMPRESS);
    unlink($file) or die("Can't remove $file: $!\n");
    SampleBackups::write_text($file, "\xFF" x 100);
}
SampleBackups::damage_checksum(SampleBackups::pool_file($Bpc, $Checksum));

# Damage two files in the pool: the first ends early, and the second has invalid data in the middle.
{
    my($short, $corrupt) = map { SampleBackups::pool_file($Bpc, $Long{$_}) } qw(short corrupt);
    chmod(oct('644'), $short, $corrupt) == 2
      or die("Can't change the mode of the pool files: $!\n");
    truncate($short, int((-s $short) / 2)) or die("Can't truncate $short: $!\n");
    open(my $fh, '+<', $corrupt) or die("Can't change $corrupt: $!\n");
    seek($fh, int((-s $corrupt) / 2), 0);
    print $fh "\xFF" x 4096;
    close($fh) or die("Can't change $corrupt: $!\n");
}

# Replace the contents of two symlinks and a device file by nothing or by other data.
{
    my %contents = (emptied => '', replaced => 'other', device => '5,78');
    foreach my $name ( sort(keys(%contents)) ) {
        my $file = SampleBackups::pool_file($Bpc, $Links{$name} || $Device);
        unlink($file) or die("Can't remove $file: $!\n");
        my $zio = BackupPC::XS::FileZIO::open($file, 1, SampleBackups::COMPRESS);
        $zio->write(\$contents{$name});
        $zio->close();
    }
}
my $Start = 1_700_000_000;
SampleBackups::backups(
    $Bpc, 'special',
    {num => 0, type => 'incr', noFill => 1, level => 1, startTime => $Start},
    {num => 1, startTime => $Start},
);
SampleBackups::backups($Bpc, 'hidden', {num => 0});

SampleBackups::store($Bpc, 'locked', 0, {'' => {'' => {home => SampleBackups::directory()}}});
SampleBackups::backups($Bpc, 'locked', {num => 0});

# Host "changing": its backup is replaced and removed by a test.
SampleBackups::store($Bpc, 'changing', 0, {
    ''   => {'' => {home => SampleBackups::directory()}},
    home => {'' => {notes => $Long{intact}}},
});
SampleBackups::backups($Bpc, 'changing', {num => 0});

# Host "overlap": two shares whose names correspond to the same path.
SampleBackups::store($Bpc, 'overlap', 0, {
    ''      => {'' => {map { $_ => SampleBackups::directory() } qw(home /home)}},
    '/home' => {'' => {both => SampleBackups::file("first\n"),  one => SampleBackups::file("1\n")}},
    'home'  => {'' => {both => SampleBackups::file("second\n"), two => SampleBackups::file("2\n")}},
});
SampleBackups::backups($Bpc, 'overlap', {num => 0});

# Host "old": a full and an incremental backup in the format of BackupPC 3. The contents of a
# hardlink are the path of its target within the share.
SampleBackups::store_v3($Bpc, 'old', 0, '/', {
    ''     => {etc => {type => BPC_FTYPE_DIR}},
    '/etc' => {
        fstab  => {data => "old\n"},
        link   => {type => BPC_FTYPE_SYMLINK, data => 'fstab'},
        wrong  => {type => BPC_FTYPE_SYMLINK, data => 'fstab'},
        long   => {type => BPC_FTYPE_SYMLINK, data => 'x' x 65_537},
        hard   => {type => BPC_FTYPE_HARDLINK, data => 'etc/fstab'},
        dot    => {type => BPC_FTYPE_HARDLINK, data => './etc/fstab'},
        chain  => {type => BPC_FTYPE_HARDLINK, data => 'etc/hard'},
        broken => {type => BPC_FTYPE_HARDLINK, data => 'etc/none'},
        loop   => {type => BPC_FTYPE_HARDLINK, data => 'etc/loop'},
    },
});
SampleBackups::store_v3($Bpc, 'old', 1, '/', {
    ''     => {etc => {type => BPC_FTYPE_DIR}},
    '/etc' => {fstab => {data => "changed\n"}},
});
SampleBackups::damage_checksum("$Top/pc/old/0/f%2f/fetc/fwrong");
SampleBackups::backups(
    $Bpc, 'old',
    {num => 0, version => '3.3.2'}, {num => 1, version => '3.3.2', type => 'incr', level => 1},
);

#------------------------------------------------------------------------------------------
# Load the program with the sample data
#------------------------------------------------------------------------------------------

my $Warnings;    # messages when the program starts
{
    no warnings 'redefine';
    local *BackupPC::Lib::new = sub { return $Bpc };
    local @ARGV = (
        '-f', '-m', '750', '-o', 'rw,no_default_permissions', '--exclude-hosts', 'HID*,none', $Top
    );
    do $Script;
    die($@) if ( $@ );
    $Warnings = messages(sub { prepare(); serve() });
}

sub names
{
    my($path) = @_;

    my @list = $Fuse{readdir}->($path, 0);
    my $status = pop(@list);
    return "error $status" if ( $status );
    return join(' ', sort(grep { !/^\.\.?$/ } map { ref($_) ? $_->[1] : $_ } @list));
}

sub attributes
{
    my($path) = @_;

    my @stat = $Fuse{getattr}->($path);
    return @stat == 1 ? {error => $stat[0]} : {
        inode => $stat[1], mode => $stat[2], nlink => $stat[3], uid => $stat[4],
        rdev  => $stat[6], size => $stat[7], mtime => $stat[9],
    };
}

# Open a file. If the program requests a refresh of the attributes, request them and repeat the
# operation, as the kernel does.
sub open_file
{
    my($path) = @_;

    my @result = $Fuse{open}->($path, 0, {});
    return @result if ( $result[0] != -ESTALE() );
    attributes($path);
    return $Fuse{open}->($path, 0, {});
}

sub contents
{
    my($path, $size, $offset) = @_;

    my($status, $handle) = open_file($path);
    return "error $status" if ( $status );
    my $data = $Fuse{read}->($path, $size || 4096, $offset || 0, $handle);
    $Fuse{release}->($path, 0, $handle);
    return $data;
}

# Read a file in blocks, as the kernel does. Return the number of bytes or the first error.
sub read_all
{
    my($path) = @_;
    my($status, $handle) = open_file($path);
    return "error $status" if ( $status );
    my $data = '';
    while ( length($data) < attributes($path)->{size} ) {
        my $block = $Fuse{read}->($path, 131072, length($data), $handle);
        return "error $block" if ( $block =~ /^-\d+\z/ );
        $data .= $block;
        last if ( length($block) < 131072 );
    }
    $Fuse{release}->($path, 0, $handle);
    return length($data);
}

# Return the messages that the program logs while it executes a function.
sub messages
{
    my($function) = @_;
    my $text = '';
    local *STDERR;
    open(STDERR, '>', \$text) or die("Can't redirect STDERR: $!\n");
    $function->();
    return $text;
}

sub target { return scalar($Fuse{readlink}->($_[0])) }

sub date { return strftime('%Y-%m-%dT%H:%M:%S', localtime(1_700_000_000 + 86400 * $_[0])) }

#------------------------------------------------------------------------------------------
# Tests
#------------------------------------------------------------------------------------------

subtest 'mount options' => sub {
    my %options = map { $_ => 1 } split(/,/, $Fuse{mountopts});
    ok($options{ro} && !$options{rw}, 'always read-only');
    ok($options{nosuid} && $options{nodev}, 'setuid programs and device files have no effect');
    add_mount_options('rw,nofail,suid,dev');
    unlike(mount_options(), qr/(^|,)(rw|nofail|suid|dev)(,|$)/, 'options of /etc/fstab ignored');
    ok(!$options{default_permissions}, 'default option disabled with no_');
    ok($options{'fsname=backuppc-fusefs'}, 'default filesystem name');
    add_mount_options('fsname=test');
    like(mount_options(), qr/(^|,)fsname=test(,|$)/, 'option with a value');

    ok($options{'attr_timeout=300'}, 'default caching');
    unlike(mount_options(), qr/(^|,)auto_cache/, 'auto_cache is implemented by the program');
    add_mount_options('no_attr_timeout');
    unlike(mount_options(), qr/(^|,)attr_timeout/, 'caching disabled with no_');
    add_mount_options('attr_timeout=5');
    like(mount_options(), qr/(^|,)attr_timeout=5(,|$)/, 'timeout changed');
    add_mount_options('umask=0,uid=1,gid=1');
    unlike(mount_options(), qr/(^|,)(umask|uid|gid)=/, 'permissions and owners not replaced');
    add_mount_options('allow_root,allow_other,no_allow_root,no_allow_other');
    unlike(mount_options(), qr/allow_(root|other)/, 'access options disabled with no_');
};

subtest 'invalid command line' => sub {
    foreach my $case (
        [2, 'cannot be combined',      '-o', 'allow_root,allow_other', $Top],
        [2, 'specify one mount point', $Top, $Top],
        [2, 'specify one mount point'],
        [2, 'invalid value for --mode', '--mode', '888', $Top],
        [2, 'invalid value for --cache', '--cache', '1', $Top],
        [2, 'there is no user called', '--user', 'no such user', $Top],
        [2, 'Unknown option',          '--unknown', $Top],
        [1, 'is not a directory',      "$Top/none"],
    ) {
        my($status, $message, @arguments) = @$case;
        my $pid = open(my $fh, '-|') // die("Can't fork: $!\n");
        if ( !$pid ) {
            open(STDERR, '>&', \*STDOUT);
            exec($^X, $Script, @arguments) or POSIX::_exit(99);
        }
        my $text = do { local $/; <$fh> };
        close($fh);
        is($? >> 8, $status, "exit status: @arguments");
        like($text, qr/^backuppc-fusefs\.pl: .*\Q$message\E/m, 'message');
    }
};

subtest 'access warning' => sub {
    my $warning = sub {
        my($mount_point, $options) = @_;
        local @ARGV = ('-o', $options, $mount_point);
        parse_command_line();
        return messages(\&check_access);
    };
    my $all = 'allow_other,no_default_permissions';
    chmod(oct('750'), $Top) or die("Can't change the permissions of $Top: $!\n");
    like($warning->('/usr', $all), qr/all users can read all files/, 'accessible mount point');
    is($warning->("$Top/conf", $all),                      '', 'protected parent directory');
    is($warning->('/usr', 'allow_other,default_permissions'), '', 'permissions enforced');
    is($warning->('/usr', 'no_allow_other,no_default_permissions'), '', 'current user only');
    local @ARGV = ($Top);
    parse_command_line();
};

subtest 'negated options' => sub {
    my $link = '/all/alpha/0/etc/link';
    local @ARGV = ('--correct-links', $Top);
    parse_command_line();
    is(target($link), "$Top/all/alpha/0/etc/fstab", '--correct-links');
    @ARGV = ('--no-correct-links', '--no-foreground', $Top);
    parse_command_line();
    is(target($link), '/etc/fstab', '--no-correct-links');
};

subtest 'symlinks' => sub {
    my $etc = '/all/alpha/0/etc';
    is(target("$etc/inner"), '/boot/../boot/firmware/config', 'unchanged by default');
    local @ARGV = ('--correct-links', $Top);
    parse_command_line();
    is(target("$etc/inner"), "$Top/all/alpha/0/boot/../boot/firmware/config",
        'corrected, in another share');
    is(target("$etc/above"), "$Top/all/alpha/0/etc/fstab", 'target above the root directory');
    is(target("$etc/outside"), "$Top/all/alpha/0/tmp/../boot/../etc/fstab",
        'target that would be outside of the backup');
    is(target("$etc/sibling"),     '../boot/kernel', 'relative symlink unchanged');
    is(target('/latest/alpha'),    '../all/alpha/3', 'virtual symlink unchanged');
    @ARGV = ('--no-correct-links', $Top);
    parse_command_line();
};

subtest 'layout' => sub {
    is(names('/'), 'all all-by-time latest oldest versions versions-metadata', 'top level');
    is(names('/all/alpha'), '0 1 2 3 4 latest oldest', 'backups by number');
    is(names('/all-by-time/alpha'), join(' ', (map { date($_) } 0 .. 4), 'latest', 'oldest'),
        'backups by start time');
    foreach my $list ( qw(all all-by-time) ) {
        is(names("/$list"),       $Hosts, "hosts without the excluded host in /$list");
        is(names("/$list/empty"), '',     "host without backups in /$list");
    }
    is(attributes('/all')->{mode}, S_IFDIR | oct('750'), 'option --mode');
    is(attributes('/all/none')->{error}, -ENOENT(), 'unknown host');
    is(attributes('/all/hidden/0')->{error}, -ENOENT(), 'excluded host');
};

subtest 'latest and oldest' => sub {
    is(names('/latest'), 'alpha changing damaged locked old overlap special',
        'only hosts with a completed backup');
    is(target('/latest/alpha'), '../all/alpha/3', 'partial backup skipped');
    is(target('/oldest/alpha'), '../all/alpha/0', 'oldest');
    is(target('/all/alpha/latest'),         3,       'latest by number');
    is(target('/all/alpha/oldest'),         0,       'oldest by number');
    is(target('/all-by-time/alpha/latest'), date(3), 'latest by start time');
    is(target('/all-by-time/alpha/oldest'), date(0), 'oldest by start time');
    is(target('/all-by-time/alpha/' . date(4)), '../../all/alpha/4', 'partial backup accessible');
    is(names('/all/unfinished'),         0,       'no completed backup, by number');
    is(names('/all-by-time/unfinished'), date(0), 'no completed backup, by start time');
    is(attributes("/$_/alpha")->{mtime}, 1_700_000_000 + 86400 * 3, "time of the host in /$_")
      foreach ( qw(all all-by-time) );
};

subtest 'shares' => sub {
    is(names("/all/alpha/$_->[0]"), $_->[1], "backup $_->[0]")
      foreach ( [0, 'boot etc'], [1, 'home'], [2, 'home'], [3, 'home'], [0, 'boot etc'] );
    is(names('/all/alpha/0/boot'), 'firmware kernel', 'share inside another share');
    is(contents('/all/alpha/0/boot/firmware/config'), "firmware\n", 'file in the inner share');
    my $firmware = attributes('/all/alpha/0/boot/firmware');
    is($firmware->{mode},  S_IFDIR | oct('700'), 'permissions of a share');
    is($firmware->{uid},   0,                    'owner of a share');
    is($firmware->{mtime}, 1_500_000_000,        'modification time of a share');
};

subtest 'shares at the same location' => sub {
    my $home = '/all/overlap/0/home';
    is(names($home),            'both both_ one two', 'files of both shares');
    is(contents("$home/both"),  "first\n",            'conflicting name, first share');
    is(contents("$home/both_"), "second\n",           'conflicting name, second share');
};

subtest 'incremental backup' => sub {
    is(names('/all/alpha/2/home'),          'notes', 'file added later is absent');
    is(contents('/all/alpha/2/home/notes'), "one\n", 'earlier contents');
    is(names('/all/alpha/3/home'),          'new notes', 'filled backup');
};

subtest 'files' => sub {
    my $etc = '/all/alpha/0/etc';
    is(names($etc), 'a b%c above empty fstab gone inner link one outside sibling tty two', 'names');
    my $fstab = attributes("$etc/fstab");
    is($fstab->{mode},  S_IFREG | oct('644'), 'mode');
    is($fstab->{uid},   1000,                 'owner');
    is($fstab->{size},  10,                   'size');
    is($fstab->{mtime}, 1_600_000_000,        'modification time');
    is(contents("$etc/fstab"),       "version 1\n", 'contents');
    is(contents("$etc/fstab", 1, 8), '1',           'read at an offset');
    is(contents("$etc/empty"),       '',            'empty file');
    my(undef, $handle) = $Fuse{open}->("$etc/fstab", 0, {});
    is($Fuse{read}->("$etc/fstab", 9, 0, $handle), 'version 1', 'sequential read');
    is($Fuse{read}->("$etc/fstab", 4, 3, $handle), 'sion',      'backward seek');
    $Fuse{release}->("$etc/fstab", 0, $handle);
    is(contents("$etc/a b%c"), "special name\n",    'special characters in a name');
    is(target("$etc/link"),    '/etc/fstab',        'symlink');
    is(attributes("$etc/tty")->{rdev}, (4 << 8) | 0x2C | (0x100 << 12), 'device number');
    is(attributes("$etc/none")->{error}, -ENOENT(), 'missing file');
};

subtest 'hardlinks' => sub {
    my($one, $two) = map { attributes("/all/alpha/0/etc/$_") } qw(one two);
    is($one->{nlink}, 2,             'link count');
    is($one->{inode}, $two->{inode}, 'same inode number');
    isnt($one->{inode}, attributes('/all/alpha/0/etc/fstab')->{inode},
        'different from other files');
    is(contents('/all/alpha/0/etc/two'), "linked\n", 'contents');
    my($old, $new) = map { attributes("/all/special/$_/home/linked") } 0, 1;
    isnt($old->{inode}, $new->{inode}, 'different backups with the same stored inode number');

    foreach my $num ( 0, 1 ) {
        my $text = messages(sub {
            is(contents("/all/special/$num/home/lost"), 'error ' . -EIO(), 'missing attributes');
        });
        like($text, qr/attributes of this hardlinked file are missing/, 'message');
    }
};

subtest 'BackupPC 3' => sub {
    my $etc = '/all/old/0/etc';
    is(names($etc), 'broken chain dot fstab hard link long loop wrong', 'full backup');
    is(names('/all/old/1/etc'), 'broken chain dot fstab hard link long loop wrong',
        'incremental backup');
    is(contents("$etc/fstab"), "old\n", 'contents');
    is(contents('/all/old/1/etc/fstab'), "changed\n", 'changed contents');
    is(target("$etc/link"), 'fstab', 'symlink');
    messages(sub {
        is(target("$etc/wrong"), -EIO(), 'symlink with a wrong checksum');
        is(target("$etc/long"),  -EIO(), 'symlink that is too long');
    });

    my($hard) = grep { ref($_) && $_->[1] eq 'hard' } $Fuse{readdir}->($etc, 0);
    my $found = attributes("$etc/hard");
    is($hard->[2][2],     0,                         'hardlink listed with an unknown type');
    is($found->{mode},    S_IFREG | oct('644'),      'type and permissions of the target');
    is($found->{size},    4,                         'size of the target');
    is($hard->[2][1],     $found->{inode},           'consistent inode number');
    is(contents("$etc/hard"), "old\n",               'contents of the target');
    is(contents("$etc/dot"),  "old\n",               'target that starts with a dot');
    is(contents("$etc/chain"), "old\n",              'target that is a hardlink');
    is(contents('/all/old/1/etc/hard'), "changed\n", 'target in the incremental backup');
    my $text = messages(sub {
        is(attributes("$etc/broken")->{error}, -EIO(), 'hardlink without a target');
    });
    like($text, qr{/etc/broken: the target of the hardlink is missing: /etc/none}, 'message');
    like(messages(sub { is(attributes("$etc/loop")->{error}, -EIO(), 'circular hardlink') }),
        qr{/etc/loop: the target of the hardlink is another hardlink}, 'message');
};

subtest 'versions' => sub {
    is(names('/versions'), $Hosts, 'hosts');
    is(names('/versions/alpha'),         'boot etc home',          'names of all backups');
    is(names('/versions/alpha/home/notes'), join(' ', map { date($_) } 1, 3, 4), 'changes only');
    is(target('/versions/alpha/home/notes/' . date(3)), '../../../../all/alpha/3/home/notes',
        'target');
    is(names('/versions/alpha/etc/gone'), date(0), 'deleted file');
};

# BackupPC records the size of device files as 0.
subtest 'versions of a device file' => sub {
    my %numbers = (0 => '4,1', 1 => '4,1', 2 => '4,2');
    foreach my $num ( sort(keys(%numbers)) ) {
        SampleBackups::store($Bpc, 'devices', $num, {
            ''   => {'' => {home => SampleBackups::directory()}},
            home => {'' => {tty => {%{SampleBackups::device($numbers{$num})}, size => 0}}},
        });
    }
    SampleBackups::backups($Bpc, 'devices', map { {num => $_} } sort(keys(%numbers)));
    add_host('devices');
    is(names('/versions/devices/home/tty'), join(' ', map { date($_) } 0, 2), 'changes only');
};

subtest 'unusual names of shares' => sub {
    my $file = sub { return {'' => {$_[0] => SampleBackups::file("$_[0]\n")}} };
    SampleBackups::store($Bpc, 'unusual', 0, {
        ''            => {'' => {map { $_ => SampleBackups::directory() } qw(/ /data ./x/../y)}},
        '/'           => $file->('data'),
        '/data'       => $file->('one'),
        './x/../y'    => $file->('two'),
    });
    SampleBackups::backups($Bpc, 'unusual', {num => 0});
    add_host('unusual');
    my $root = '/all/unusual/0';
    is(contents("$root/data"), "data\n", 'file at the location of a share');
    is(names("$root/data_"),   'one',    'the share has a suffix');
    is(names($root), 'data data_ x', 'top directory');
    is(names("$root/x/y"), 'two', 'the components "." and ".." are ignored');
};

subtest 'versions of a file that is also a directory' => sub {
    my $directory = {'' => {log => SampleBackups::directory()}, '/log' => {}};
    my $store     = sub {
        my($num, $home) = @_;
        my $shares = {'' => {'' => {home => SampleBackups::directory()}}, home => $home};
        SampleBackups::store($Bpc, 'mixed', $num, $shares);
    };
    $store->(0, {'' => {log => SampleBackups::file("a\n")}});
    $store->(1, {'' => {log => SampleBackups::file("b\n")}});
    $store->(2, {'' => {log => SampleBackups::file("a\n")}});
    $directory->{'/log'} = {map { $_ => SampleBackups::file("$_\n") } 'today', date(0)};
    $store->(3, $directory);
    SampleBackups::backups($Bpc, 'mixed', map { {num => $_} } 0 .. 3);
    add_host('mixed');
    my $log = '/versions/mixed/home/log';
    is(names($log), join(' ', date(0), date(0) . '_', date(1), date(2), 'today'),
        'names and versions, including a file that is changed back');
    is(names("$log/" . date(0)), date(3), 'file with the name of a version');
    is(target("$log/" . date(0) . '_'), '../../../../all/mixed/0/home/log', 'version');
};

subtest 'versions of metadata' => sub {
    my $acl = sub {
        my($mask) = @_;    # as stored by rsync, which transfers the mask of one file for several
        return {'user.rsync.%aacl' => pack('V*', 0x80, 4, $mask, 0x80, 2001, 0x80000007)};
    };
    my $file = sub { return SampleBackups::file(@_) };
    my @steps = (    # contents of directory "home"
        {file => $file->("a\n"),                      sub => ['755'], acl => $acl->(5)},
        {file => $file->("b\n", mtime => 5),          sub => ['755'], acl => $acl->(7)},
        {file => $file->("b\n", mode => oct('600')),  sub => ['700'], acl => $acl->(7)},
        {file => $file->("b\n", mode => oct('600'), uid => 5), sub => ['700'], acl => undef},
        {file => $file->("b\n", mode => oct('600'), uid => 5, xattr => {'user.x' => 1}),
            sub => ['700'], acl => undef},
    );
    foreach my $num ( 0 .. $#steps ) {
        my $step = $steps[$num];
        SampleBackups::store($Bpc, 'metadata', $num, {
            ''   => {'' => {home => SampleBackups::directory()}},
            home => {
                ''     => {
                    file  => $step->{file},
                    acl   => SampleBackups::file("acl\n", xattr => $step->{acl} || {}),
                    sub   => SampleBackups::directory(mode => oct($step->{sub}[0]), mtime => $num),
                },
                '/sub' => {same => SampleBackups::file("$num\n")},
            },
        });
    }
    SampleBackups::backups($Bpc, 'metadata', map { {num => $_} } 0 .. $#steps);
    add_host('metadata');

    my $home  = '/versions-metadata/metadata/home';
    my $dates = sub { return join(' ', map { date($_) } @_) };
    is(names("$home/file"),     $dates->(0, 2, 3, 4),     'permissions, owner and others');
    is(names("$home/acl"),      $dates->(0, 3),           'ACL removed, stored mask ignored');
    is(names("$home/sub"),      $dates->(0, 2) . ' same', 'directory and its contents');
    is(names("$home/sub/same"), $dates->(0),              'change of contents only');
    is(names('/versions-metadata/metadata'), 'home',  'no versions of the root of a host');
    is(target("$home/file/" . date(2)), '../../../../all/metadata/2/home/file', 'target');
    is(attributes("$home/sub")->{mode}, S_IFDIR | oct('700'), 'permissions of a private directory');
    is(names('/versions/metadata/home/file'), $dates->(0, 1), 'versions of the contents');
    is(names('/versions/metadata/home/sub'),  'same',         'without those of directories');
};

subtest 'permissions in /versions' => sub {
    my $firmware = attributes('/versions/alpha/boot/firmware');
    is($firmware->{mode}, S_IFDIR | oct('700'), 'private directory');
    is($firmware->{uid},  0,                    'owner');

    my $directory = sub {
        my($mode, $uid, $gid, %extra) = @_;
        return SampleBackups::directory(mode => oct($mode), uid => $uid, gid => $gid, %extra);
    };
    my $version = {};
    foreach my $step (
        ['755', 1, 1, '755', 'first backup'],
        ['750', 1, 1, '750', 'restricted later'],
        ['755', 1, 1, '750', 'restriction retained'],
        ['755', 1, 2, '700', 'other group'],
        ['755', 2, 2, '0',   'other owner'],
    ) {
        my($mode, $uid, $gid, $expected, $name) = @$step;
        restrict_access($version, $directory->($mode, $uid, $gid));
        is(sprintf('%o', $version->{mode}), $expected, $name);
        is("$version->{uid} $version->{gid}", "$uid $gid", 'owner of the latest backup');
    }
    my $acl = {'user.rsync.%aacl' => pack('V*', 0x80, 0, 5, 0x80, 2001, 0x80000005)};
    restrict_access($version = {}, $directory->('750', 1, 1, xattr => $acl));
    is(sprintf('%o', $version->{mode}), '700', 'the mask of an ACL does not apply to the group');
};

# Return the names in a directory below /versions whose contents match, as "grep -l" does. Symlinks
# are followed. A target outside the mount point is returned as "outside TARGET".
sub search_versions
{
    my($path, $pattern) = @_;
    my @found;

    foreach my $name ( split(/ /, names($path)) ) {
        my $file = "$path/$name";
        while ( S_ISLNK(attributes($file)->{mode} || 0) ) {
            my $target = target($file);
            if ( $target =~ m{^/} ) {
                return "outside $target" if ( $target !~ s{^\Q$Top\E/}{/} );
                $file = $target;
            } else {
                $file =~ s{[^/]*$}{$target};
                1 while ( $file =~ s{/[^/]+/\.\.(?=/|$)}{} );
            }
        }
        push(@found, $name) if ( contents($file) =~ $pattern );
    }
    return join(' ', @found);
}

subtest 'search all versions' => sub {
    my $notes = '/versions/alpha/home/notes';
    is(search_versions($notes, qr/^three/),     date(3), 'one version');
    is(search_versions($notes, qr/^(?:one|four)/), join(' ', date(1), date(4)), 'several versions');
    is(search_versions($notes, qr/^none/),      '',      'no version');
    is(search_versions('/versions/alpha/etc/gone', qr/deleted/), date(0), 'deleted file');

    my $link = '/versions/alpha/etc/link';
    is(search_versions($link, qr/version/), 'outside /etc/fstab', 'absolute symlink');
    local @ARGV = ('--correct-links', $Top);
    parse_command_line();
    is(search_versions($link, qr/version/), date(0), 'absolute symlink with --correct-links');
    @ARGV = ('--no-correct-links', $Top);
    parse_command_line();
};

subtest 'changes while mounted' => sub {
    SampleBackups::backups($Bpc, 'alpha', @Backups[0 .. 3], {num => 4});
    next_check();
    is(target('/latest/alpha'), '../all/alpha/4', 'completed backup becomes the latest');
    is(contents('/all/alpha/4/home/notes'), "four\n", 'contents of the new backup');
    is(target('/all-by-time/alpha/latest'), date(4), 'the same by start time');
};

subtest 'backup replaced and removed during use' => sub {
    my $notes = '/all/changing/0/home/notes';
    my $text  = "intact\n" . SampleBackups::long_text();
    my(undef, $handle) = $Fuse{open}->($notes, 0, {});
    is($Fuse{read}->($notes, 6, 0, $handle), 'intact', 'file opened');

    unlink(glob("$Top/pc/changing/0/fhome/attrib*")) or die("Can't remove the list of files: $!\n");
    SampleBackups::store($Bpc, 'changing', 0, {
        home => {'' => {notes => SampleBackups::file("replaced\n")}},
    });
    SampleBackups::backups($Bpc, 'changing', {num => 0, startTime => 1_700_000_500});
    next_check();
    ok(contents($notes) eq "replaced\n", 'new contents');
    is($Fuse{read}->($notes, 100, 500_000, $handle), substr($text, 500_000, 100),
        'open file unchanged');

    SampleBackups::backups($Bpc, 'changing');
    next_check();
    is(attributes($notes)->{error}, -ENOENT(), 'removed backup');
    is(names('/all/changing'),      '',        'host without backups');
    unlike(names('/latest'), qr/changing/, 'no latest backup');
    is($Fuse{read}->($notes, 100, 600_000, $handle), substr($text, 600_000, 100),
        'open file still readable');
    $Fuse{release}->($notes, 0, $handle);
};

# Execute a function when the program calls another function for the first time, or for the first
# time with a first argument that matches a pattern.
sub during
{
    my($name, $change, $request, $pattern) = @_;
    my $original = main->can($name);
    my $is_done;
    no strict 'refs';
    no warnings 'redefine';
    local *{"main::$name"} = sub {
        my @result = $original->(@_);
        $change->() if ( (!$pattern || $_[0] =~ $pattern) && !$is_done++ );
        return wantarray ? @result : $result[-1];
    };
    return $request->();
}

subtest 'changes during a request' => sub {
    my @list = (@Backups[0 .. 2], {num => 3}, {num => 4});
    SampleBackups::backups($Bpc, 'alpha', @list);
    next_check();

    # Backup 3 becomes a set of differences from backup 4, and does not contain "notes" anymore.
    my($attrib) = glob("$Top/pc/alpha/3/fhome/attrib*");
    my $differences = sub {
        rename($attrib, "$Top/keep") or die("Can't rename $attrib: $!\n");
        my %files = (new => SampleBackups::file("new\n"));
        SampleBackups::store($Bpc, 'alpha', 3, {home => {'' => \%files}});
        SampleBackups::backups(
            $Bpc, 'alpha', @list[0 .. 2], {num => 3, noFill => 1, type => 'incr'}, $list[4]);
    };
    my $names = during('load_backup', $differences, sub { names('/all/alpha/3/home') });
    is($names, 'new notes', 'differences combined with the next backup');

    unlink(glob("$Top/pc/alpha/3/fhome/attrib*[0-9a-f]"))
      or die("Can't remove the differences: $!\n");
    rename("$Top/keep", $attrib) or die("Can't restore $attrib: $!\n");
    SampleBackups::backups($Bpc, 'alpha', @list[0 .. 3]);
    next_check();
    $names = during('virtual_link', sub { SampleBackups::backups($Bpc, 'alpha', @list) },
        sub { names('/versions/alpha/home/notes') });
    is($names, join(' ', map { date($_) } 1, 3, 4), 'versions of a file');
};

subtest 'permanent changes during a request' => sub {
    my $time   = 1_800_000_000;
    my $change = sub {
        SampleBackups::backups($Bpc, 'restless', {num => 0, endTime => $time++});
    };
    SampleBackups::store($Bpc, 'restless', 0, {'' => {'' => {home => SampleBackups::directory()}}});
    $change->();
    add_host('restless');
    my $load = \&load_backup;
    no warnings 'redefine';
    local *load_backup = sub { $change->(); return $load->(@_) };
    my $text = messages(sub {
        is(names('/all/restless/0'), 'error ' . -EIO(), 'the number of attempts is limited');
    });
    like($text, qr/the backups are changing/, 'message');
};

subtest 'list of backups is replaced' => sub {
    my $list = "$Top/pc/alpha/backups";
    rename($list, "$list.old") or die("Can't rename $list: $!\n");
    next_check();
    my $child = fork() // die("Can't fork: $!\n");
    if ( !$child ) {
        select(undef, undef, undef, 0.3);
        rename("$list.old", $list);
        POSIX::_exit(0);
    }
    like(names('/all/alpha'), qr/^0 1 /, 'the program waits for the new list');
    waitpid($child, 0);

    # The replacement is never completed. A wait would delay all requests.
    rename($list, "$list.old") or die("Can't rename $list: $!\n");
    my $access = sub {
        next_check();
        my $start = Time::HiRes::time();
        messages(sub { is(names('/all/alpha'), 'error ' . -EIO(), 'incomplete list') });
        return Time::HiRes::time() - $start;
    };
    cmp_ok($access->(), '>=', 1, 'the program waits');
    cmp_ok($access->(), '<',  1, 'the program waits only once');
    rename("$list.old", $list) or die("Can't rename $list.old: $!\n");
    next_check();
    like(names('/all/alpha'), qr/^0 1 /, 'accessible again');
};

subtest 'backup is renamed' => sub {
    my $pc = "$Top/pc/alpha";
    rename("$pc/4", "$pc/5") && mkdir("$pc/4") or die("Can't rename backup 4: $!\n");
    discard_cache();
    my $text = messages(sub {
        is(names('/all/alpha/4'), 'error ' . -EBUSY(), 'not displayed as empty');
    });
    like($text, qr/BackupPC is changing backup 4 of alpha/, 'message');
    rmdir("$pc/4") && rename("$pc/5", "$pc/4") or die("Can't restore backup 4: $!\n");
    is(names('/all/alpha/4/home'), 'notes', 'accessible again');

    # The list of backups is updated while the program waits.
    rename("$pc/4", "$pc/5") && mkdir("$pc/4") or die("Can't rename backup 4: $!\n");
    discard_cache();
    my $update = sub {
        SampleBackups::store($Bpc, 'alpha', 4, {
            home => {'' => {new => SampleBackups::file("new\n")}},
        });
        SampleBackups::backups($Bpc, 'alpha', @Backups[0 .. 3],
            {num => 4, type => 'incr', noFill => 1}, {num => 5, type => 'active'});
    };
    is(during('names_in', $update, sub { names('/all/alpha/4') }), 'home', 'top directory');
    is(names('/all/alpha/4/home'), 'new notes', 'differences combined with the new backup');
    remove_tree("$pc/4");
    rename("$pc/5", "$pc/4") or die("Can't restore backup 4: $!\n");
    SampleBackups::backups($Bpc, 'alpha', @Backups[0 .. 3], {num => 4});
    next_check();

    # The empty directory has not been created yet.
    rename("$pc/4", "$pc/5") or die("Can't rename backup 4: $!\n");
    discard_cache();
    my $create = sub { mkdir("$pc/4"); $update->() };
    is(during('names_in', $create, sub { names('/all/alpha/4') }), 'home', 'missing directory');
    remove_tree("$pc/4");
    rename("$pc/5", "$pc/4") or die("Can't restore backup 4: $!\n");
    SampleBackups::backups($Bpc, 'alpha', @Backups[0 .. 3], {num => 4});
    next_check();
};

# BackupPC writes a temporary file, renames it, and then removes the previous file.
subtest 'list of files is replaced' => sub {
    my $dir   = "$Top/pc/replaced/0/fhome";
    my $store = sub {
        my(@names) = @_;
        SampleBackups::store($Bpc, 'replaced', 0, {
            ''   => {'' => {home => SampleBackups::directory()}},
            home => {'' => {map { $_ => SampleBackups::file("$_\n") } @names}},
        });
    };
    $store->('one');
    SampleBackups::backups($Bpc, 'replaced', {num => 0});
    add_host('replaced');
    my($attrib) = glob("$dir/attrib_*");
    my $replace = sub {
        $store->('one', 'two');
        unlink($attrib) or die("Can't remove $attrib: $!\n");
    };
    is(during('find_attrib', $replace, sub { names('/all/replaced/0/home') }, qr/fhome/),
        'one two', 'while it is read');

    # The position of a file in the directory depends on the filesystem.
    my @files = (glob("$dir/attrib_*"), "$dir/attrib.123");
    foreach my $order ( [0, 1], [1, 0] ) {
        unlink(@files);
        SampleBackups::write_text($_, '') foreach ( @files[@$order] );
        discard_cache();
        is(names('/all/replaced/0/home'), 'one two', "temporary file, order @$order");
    }
};

subtest 'refreshed attributes' => sub {
    my $home  = '/all/refreshed/0/home';
    my $store = sub {
        my($text) = @_;
        unlink(glob("$Top/pc/refreshed/0/fhome/attrib*"));
        my %files = map { $_ => SampleBackups::file("$_\n") } 1 .. 1200;
        SampleBackups::store($Bpc, 'refreshed', 0, {
            ''   => {'' => {home => SampleBackups::directory()}},
            home => {'' => {notes => SampleBackups::file($text), %files}},
        });
        SampleBackups::backups($Bpc, 'refreshed', {num => 0, endTime => length($text)});
        next_check();
    };
    my $status = sub {
        my($name) = @_;
        my($status, $handle) = $Fuse{open}->("$home/$name", 0, {});
        $Fuse{release}->("$home/$name", 0, $handle) if ( !$status );
        return $status;
    };
    $store->("first\n");
    add_host('refreshed');
    is($status->('notes'), 0, 'unchanged backup');
    $store->("changed\n");
    is($status->('notes'), -ESTALE(), 'changed backup');
    is(scalar(grep { $status->($_) != -ESTALE() } 1 .. 1200), 0, 'many other files are opened');
    attributes("$home/notes");
    is($status->('notes'), 0, 'second attempt');
    $store->("changed again\n");
    is($status->('notes'), -ESTALE(), 'changed again within a short time');
    $Elapsed += 302;
    is($status->('notes'), 0, 'attributes have expired');
};

# The size and modification time of a file can be the same although its contents have changed.
subtest 'contents retained by the kernel' => sub {
    my $store = sub {
        my($text, $time) = @_;
        unlink(glob("$Top/pc/retained/0/fhome/attrib*"));
        SampleBackups::store($Bpc, 'retained', 0, {
            ''   => {'' => {home => SampleBackups::directory()}},
            home => {'' => {notes => SampleBackups::file($text)}},
        });
        SampleBackups::backups($Bpc, 'retained', {num => 0, endTime => $time});
        next_check();
    };
    my $keeps = sub {
        my $path = '/all/retained/0/home/notes';
        attributes($path);
        my($status, $handle) = $Fuse{open}->($path, 0, my $info = {});
        $Fuse{release}->($path, 0, $handle) if ( !$status );
        return $info->{keep_cache};
    };
    $store->("AAAA\n", 1);
    add_host('retained');
    is($keeps->(), 1, 'unchanged backup');
    $store->("BBBB\n", 2);
    is($keeps->(), 0, 'replaced backup');
    is($keeps->(), 0, 'the contents can change again');
    $Elapsed += 302;
    is($keeps->(), 1, 'the contents are known, and the backup is complete');
    $store->("CCCC\n", 3);
    names('/all/retained');    # the change is detected
    $Elapsed += 302;
    is($keeps->(), 0, 'first access a long time after the change');
    is($keeps->(), 1, 'second access');
    add_mount_options('no_auto_cache');
    is($keeps->(), 0, 'no_auto_cache');
    add_mount_options('auto_cache');
};

# Host "flux": BackupPC changes the backups while they are accessed. The directory "home" contains
# the file "notes" and the subdirectory "sub".
my $Busy = 'error ' . -EBUSY();
my @Incr = (type => 'incr', noFill => 1, level => 1);

# Replace the attributes of directories in a backup, see SampleBackups::store(). The modification
# times of consecutive changes differ.
sub change_backup
{
    my($num, $shares) = @_;

    sleep(0.02);
    foreach my $share ( keys(%$shares) ) {
        foreach my $path ( keys(%{$shares->{$share}}) ) {
            unlink(glob("$Top/pc/flux/$num/" . stored_location($share, $path) . '/attrib*'));
        }
    }
    SampleBackups::store($Bpc, 'flux', $num, $shares);
    sleep(0.02);
    discard_cache();
    $Elapsed += 10;
    return;
}

# Replace the list of backups.
sub change_list
{
    my(@backups) = @_;

    sleep(0.02);
    SampleBackups::backups($Bpc, 'flux', @backups);
    sleep(0.02);
    next_check();
    return;
}

# Start a backup: backup 1 becomes the one in progress, and its contents are older than its start.
sub start_backup
{
    my $old = CORE::time() - 1000;
    finddepth(sub { utime($old, $old, $_) or die("Can't change the time of $_: $!\n") },
        "$Top/pc/flux/1");
    change_list({num => 0, @Incr}, {num => 1, type => 'active', startTime => CORE::time()});
    return;
}

# Return the attributes of the directory "home" with the specified contents of "notes".
sub flux_home
{
    my($text, @other) = @_;
    my %files = (notes => SampleBackups::file($text), sub => SampleBackups::directory(), @other);
    return {home => {'' => \%files}};
}

# Prepare backup 0, which consists of differences, and backup 1.
sub create_flux
{
    remove_tree("$Top/pc/flux");
    SampleBackups::store($Bpc, 'flux', 1, {
        ''   => {'' => {home => SampleBackups::directory()}},
        home => {'/sub' => {inner => SampleBackups::file("inner\n")}},
    });
    SampleBackups::store($Bpc, 'flux', 1, flux_home("1\n"));
    mkdir("$Top/pc/flux/0") or die("Can't create backup 0: $!\n");
    change_list({num => 0, @Incr}, {num => 1});
    return;
}
sub notes { return contents("/all/flux/$_[0]/home/notes") }

add_host('flux');

subtest 'directory changed by a backup in progress' => sub {
    my $home = '/all/flux/0/home';
    create_flux();
    start_backup();
    is(notes(0), "1\n", 'not changed yet');
    change_backup(1, flux_home("2\n"));
    my $text = messages(sub { is(names($home), $Busy, 'changed directory') });
    like($text, qr/BackupPC is changing backup 0 of flux/, 'message');
    is(attributes("$home/notes")->{error}, -EBUSY(), 'changed file');
    is(attributes("$home/none")->{error},  -EBUSY(), 'name that is not known to exist');
    is(names("$home/sub"), 'inner', 'subdirectory');
    is(notes(1), "2\n", 'backup in progress');
    is(names('/versions/flux/home'), '', 'not included in /versions');

    SampleBackups::store($Bpc, 'flux', 0, {home => {'' => {notes => SampleBackups::file("1\n")}}});
    is(names($home), $Busy, 'cached');
    $Elapsed += 10;
    is(notes(0), "1\n", 'the previous attributes are available');
    is(names($home), 'notes sub', 'complete directory');
    is(names('/versions/flux/home/notes'), date(0), 'included in /versions');

    change_backup(1, flux_home("3\n"));
    is(names($home), $Busy, 'changed again');
    change_list({num => 0, @Incr}, {num => 1});
    is(notes(0), "1\n", 'the backup has been completed');
};

subtest 'file that a later backup contains as a directory' => sub {
    my $old = CORE::time() - 1000;
    create_flux();
    change_backup(0, {home => {'' => {sub => SampleBackups::file("file\n")}}});
    change_list({num => 0, @Incr}, {num => 1});
    is(contents('/all/flux/0/home/sub'), "file\n", 'before the backup');

    # Backup 2 is in progress. "sub" is a file in backup 0, and a directory in backups 1 and 2.
    rename("$Top/pc/flux/1", "$Top/pc/flux/2") or die("Can't rename backup 1: $!\n");
    mkdir("$Top/pc/flux/1") or die("Can't create backup 1: $!\n");
    finddepth(sub { utime($old, $old, $_) or die("Can't change the time of $_: $!\n") },
        "$Top/pc/flux/2");
    change_list({num => 0, @Incr}, {num => 1, @Incr},
        {num => 2, type => 'active', startTime => CORE::time()});
    is(contents('/all/flux/0/home/sub'), "file\n", 'not changed yet');
    change_backup(2, flux_home("2\n"));
    messages(sub {
        is(attributes('/all/flux/0/home/sub')->{error}, -EBUSY(), 'not displayed as a directory');
    });
    SampleBackups::store($Bpc, 'flux', 1, {home => {'' => {notes => SampleBackups::file("1\n")}}});
    is(contents('/all/flux/1/home/notes'), "1\n", 'attributes stored within the same second');
    is(names('/all/flux/1/home/sub'), 'inner', 'directory in the preceding backup');
    $Elapsed += 10;
    is(contents('/all/flux/0/home/sub'), "file\n", 'the previous attributes are available');
};

subtest 'file replaced by a directory during a backup' => sub {
    create_flux();
    change_backup(1, flux_home("1\n", item => SampleBackups::file("file\n")));
    start_backup();
    change_backup(1, {
        home => {
            ''      => {%{flux_home("1\n")->{home}{''}}, item => SampleBackups::directory()},
            '/item' => {new => SampleBackups::file("new\n")},
        },
    });

    # BackupPC has stored the previous contents of the directory, but not yet those of its parent.
    SampleBackups::store($Bpc, 'flux', 0, {home => {'/item' => {new => SampleBackups::deleted()}}});
    discard_cache();
    messages(sub {
        is(names('/all/flux/0/home/item'), $Busy, 'not displayed as an empty directory');
    });
    is(names('/all/flux/0/home/sub'), 'inner', 'directory that has not changed');
    SampleBackups::store($Bpc, 'flux', 0,
        {home => {'' => {item => SampleBackups::file("file\n")}}});
    $Elapsed += 10;
    is(contents('/all/flux/0/home/item'), "file\n", 'the previous attributes are available');
};

subtest 'attributes moved while a directory is read' => sub {
    create_flux();
    start_backup();
    names('/all/flux/0');
    my $move = sub {
        change_backup(1, flux_home("2\n"));
        SampleBackups::store($Bpc, 'flux', 0, {
            home => {'' => {notes => SampleBackups::file("1\n")}},
        });
    };
    is(during('read_attributes', $move, sub { notes(0) }), "1\n", 'after the backup in progress');
    is(notes(1), "2\n", 'backup in progress');
};

subtest 'directory deleted during a backup' => sub {
    create_flux();
    my $home = "$Top/pc/flux/1/fhome";
    remove_tree("$home/fsub");
    start_backup();
    is(names('/all/flux/0/home/sub'), '', 'empty directory that does not exist on disk');

    # The directory is removed on disk before the attributes of its parent directory are updated.
    create_flux();
    start_backup();
    remove_tree("$home/fsub");
    discard_cache();
    is(names('/all/flux/0/home/sub'), $Busy, 'deleted directory');
    change_backup(1, {home => {'' => {notes => SampleBackups::file("1\n")}}});
    change_backup(0, {home => {'' => {sub => SampleBackups::directory()}}});
    is(names('/all/flux/0/home'),     'notes sub', 'parent directory');
    is(names('/all/flux/0/home/sub'), $Busy,       'its attributes are not complete yet');
    change_backup(0, {home => {'/sub' => {inner => SampleBackups::file("inner\n")}}});
    change_list({num => 0, @Incr}, {num => 1});
    is(names('/all/flux/0/home/sub'), 'inner', 'the backup has been completed');
};

subtest 'hardlink changed by a backup in progress' => sub {
    my %link  = (nlinks => 2, inode => 7);
    my @entry = (one => SampleBackups::file('', %link));
    my $store = sub {
        my($num, $text) = @_;
        sleep(0.02);
        SampleBackups::store_inode('flux', $num, 7, SampleBackups::file($text, %link));
        discard_cache();
        $Elapsed += 10;
    };
    create_flux();
    change_backup(1, flux_home("1\n", @entry));
    $store->(1, "old\n");
    start_backup();
    is(contents('/all/flux/0/home/one'), "old\n", 'not changed yet');
    $store->(1, "new\n");
    is(attributes('/all/flux/0/home/one')->{error}, -EBUSY(), 'changed');
    is(names('/all/flux/0/home'), 'notes one sub', 'the directory is not affected');
    is(notes(0), "1\n", 'other file');
    $store->(0, "old\n");
    is(contents('/all/flux/0/home/one'), "old\n", 'the previous attributes are available');
    is(contents('/all/flux/1/home/one'), "new\n", 'backup in progress');

    # BackupPC stores the previous attributes while they are requested.
    $store->(1, "newer\n");
    my $moved = SampleBackups::file("moved\n", %link);
    my $inode = sub {
        sleep(0.02);
        SampleBackups::store_inode('flux', 0, 7, $moved);
    };
    unlink(glob("$Top/pc/flux/0/inode/*/attrib*")) or die("Can't remove the attributes: $!\n");
    is(during('inode_attributes', $inode, sub { contents('/all/flux/0/home/one') }), "moved\n",
        'stored during the request');

    # The attributes of the inode are stored after the entry of the file.
    my $two = SampleBackups::file('', nlinks => 2, inode => 70_000);
    change_backup($_, flux_home("1\n", two => {%$two})) foreach ( 1, 0 );
    messages(sub {
        is(attributes("/all/flux/$_/home/two")->{error}, -EBUSY(), "no attributes yet, backup $_")
          foreach ( 0, 1 );
    });
    change_list({num => 0, @Incr}, {num => 1});
    is(attributes("/all/flux/$_/home/two")->{error} // 0, 0, "missing attributes, backup $_")
      foreach ( 0, 1 );
    messages(sub {
        is(contents('/all/flux/0/home/two'), 'error ' . -EIO(), 'contents without attributes');
    });
};

subtest 'backup merged into the preceding one' => sub {
    my $home = "$Top/pc/flux/1/fhome";
    my @list = ({num => 0, @Incr}, {num => 1, @Incr}, {num => 2});
    create_flux();
    SampleBackups::store($Bpc, 'flux', 2, {'' => {'' => {home => SampleBackups::directory()}}});
    SampleBackups::store($Bpc, 'flux', 2, flux_home("3\n"));
    change_backup(1, {home => {'' => {notes => SampleBackups::file("2\n")}}});
    change_backup(0, {home => {'' => {sub => SampleBackups::file("file\n")}}});
    change_list(@list);
    is(notes($_), "2\n", "backup $_ before the deletion") foreach ( 0, 1 );
    is(contents('/all/flux/0/home/sub'), "file\n", 'file that has become a directory');

    mkdir("$Top/pc/flux/0/refCnt") or die("Can't create a directory: $!\n");
    SampleBackups::write_text("$Top/pc/flux/0/refCnt/needFsck.del", '');
    sleep(0.02);
    discard_cache();
    is(notes(0), "2\n", 'directory that has not been merged yet');
    unlink(glob("$home/attrib*")) or die("Can't remove the attributes: $!\n");
    discard_cache();
    utime(time, time, $home) or die("Can't change the time of $home: $!\n");
    messages(sub {
        is(names("/all/flux/$_/home"), $Busy, "backup $_ during the merge") foreach ( 0, 1 );
        is(attributes('/all/flux/0/home/sub')->{error}, -EBUSY(), 'not displayed as a directory');
    });
    unlink(glob("$Top/pc/flux/1/attrib*")) or die("Can't remove the list of shares: $!\n");
    discard_cache();
    is(names('/all/flux/0'), 'home', 'list of shares during the merge');
    SampleBackups::store($Bpc, 'flux', 0, {home => {'' => {notes => SampleBackups::file("2\n")}}});
    my($attrib) = glob("$Top/pc/flux/0/fhome/attrib*");
    utime(time, time + 1, $attrib) or die("Can't change the time of $attrib: $!\n");
    $Elapsed += 10;
    is(notes(0), "2\n", 'merged');
    messages(sub { is(names('/all/flux/1/home'), $Busy, 'deleted backup') });
    change_list(@list[0, 2]);
    is(notes(0), "2\n", 'the deletion is complete');
    is(notes(2), "3\n", 'next backup');
};

# Indicate that BackupPC_backupDelete is changing a backup of host "flux".
sub start_deletion
{
    my($num) = @_;

    sleep(0.02);
    mkdir("$Top/pc/flux/$num/refCnt") or die("Can't create a directory: $!\n");
    SampleBackups::write_text("$Top/pc/flux/$num/refCnt/needFsck.del", '');
    sleep(0.02);
    discard_cache();
    return;
}

# BackupPC removes or moves the subdirectories of a directory before it stores the attributes.
subtest 'merge of a directory with a new subdirectory' => sub {
    my $home = "$Top/pc/flux/1/fhome";
    create_flux();
    change_backup(0, {home => {'' => {sub => SampleBackups::deleted()}}});
    change_list({num => 0, @Incr}, {num => 1});
    is(names('/all/flux/0/home'), 'notes', 'before the deletion');
    start_deletion(0);
    unlink(glob("$home/attrib*")) or die("Can't remove the attributes: $!\n");
    foreach my $age ( 0, 3, 3600 ) {
        $Elapsed += $age;
        discard_cache();
        messages(sub { is(names('/all/flux/0/home'), $Busy, "after $age more seconds") });
    }
    mkdir("$Top/pc/flux/0/fhome/fsub") or die("Can't create a directory: $!\n");
    remove_tree("$home/fsub");
    touch("$Top/pc/flux/0/fhome");
    $Elapsed += 3;
    discard_cache();
    messages(sub { is(names('/all/flux/0/home'), $Busy, 'the subdirectory has been moved') });
    change_backup(0, flux_home("1\n"));
    is(names('/all/flux/0/home'), 'notes sub', 'merged');
};

subtest 'slow merge of a directory without subdirectories' => sub {
    my $home = "$Top/pc/flux/1/fhome";
    create_flux();
    change_backup(1, {home => {'' => {notes => SampleBackups::file("1\n")}}});
    remove_tree("$home/fsub");
    change_backup(0, {home => {'' => {other => SampleBackups::file("0\n")}}});
    is(names('/all/flux/0/home'), 'notes other', 'before the deletion');
    start_deletion(0);
    unlink(glob("$home/attrib*")) or die("Can't remove the attributes: $!\n");
    touch($home);
    foreach my $age ( 0, 30 ) {
        $Elapsed += $age;
        discard_cache();
        messages(sub { is(names('/all/flux/0/home'), $Busy, "after $age seconds") });
    }
    $Elapsed += 60;
    discard_cache();
    is(names('/all/flux/0/home'), 'other', 'considered complete, as nothing is stored');
};

# An interrupted deletion can leave the file needFsck.del.
subtest 'deletion that is no longer in progress' => sub {
    create_flux();
    mkdir("$Top/pc/flux/1/fvacant") or die("Can't create a directory: $!\n");
    my %shares = map { $_ => SampleBackups::directory() } qw(home vacant);
    change_backup(1, {'' => {'' => \%shares}});
    start_deletion(0);
    touch("$Top/pc/flux/1/fvacant");
    messages(sub { is(names('/all/flux/1/vacant'), $Busy, 'in progress') });
    $Elapsed += 10;
    utime(time, time, "$Top/pc/flux/backups") or die("Can't change a time: $!\n");
    discard_cache();
    is(names('/all/flux/1/vacant'), '', 'the list of backups is more recent');
};

subtest 'deletion of a share at the same location as another one' => sub {
    my %shares = map { $_ => SampleBackups::directory() } qw(home /home);
    my %second = ('/home' => {'' => {second => SampleBackups::file("2\n")}});
    create_flux();
    change_backup(1, {'' => {'' => \%shares}, %second});
    change_list({num => 1});
    is(names('/all/flux/1/home'), 'notes second sub', 'before the deletion');
    my $dir = "$Top/pc/flux/1/f%2fhome";
    unlink(glob("$dir/attrib*")) or die("Can't remove the attributes: $!\n");
    touch($dir);
    discard_cache();
    messages(sub { is(names('/all/flux/1/home'), $Busy, 'during the deletion') });
    SampleBackups::store($Bpc, 'flux', 1, \%second);
    $Elapsed += 10;
    is(names('/all/flux/1/home'), 'notes second sub', 'the result is temporary');
};

subtest 'merge of a share' => sub {
    my $dir    = "$Top/pc/flux";
    my $shares = {map { $_ => SampleBackups::directory() } qw(home data)};
    my $data   = {data => {'' => {file => SampleBackups::file("data\n")}}};
    create_flux();
    change_backup(1, {'' => {'' => $shares}, %$data});
    change_backup(0, {'' => {'' => {home => SampleBackups::directory(mtime => 1)}}});
    change_list({num => 0, @Incr}, {num => 1});
    is(names('/all/flux/0'), 'data home', 'before the deletion');
    start_deletion(0);
    unlink(glob("$dir/1/attrib*")) or die("Can't remove the list of shares: $!\n");
    discard_cache();
    messages(sub { is(names('/all/flux/0'), $Busy, 'the share has not been moved') });
    rename("$dir/1/fdata", "$dir/0/fdata") or die("Can't move a share: $!\n");
    discard_cache();
    messages(sub { is(names('/all/flux/0'), $Busy, 'the share is not in the list') });
    change_backup(0, {'' => {'' => $shares}});
    is(names('/all/flux/0'),      'data home', 'merged');
    is(names('/all/flux/0/data'), 'file',      'contents of the share');
};

# BackupPC does not merge backups into those of BackupPC 3.
subtest 'deletion of the first backup of BackupPC 4' => sub {
    create_flux();
    my @old = (version => '3.3.2', type => 'incr', level => 1, noFill => 1);
    change_list({num => 0, @old}, {num => 1});
    is(names('/all/flux/1/home'), 'notes sub', 'before the deletion');
    unlink(glob("$Top/pc/flux/1/fhome/attrib*")) or die("Can't remove the attributes: $!\n");
    touch("$Top/pc/flux/1/fhome");
    discard_cache();
    messages(sub { is(names('/all/flux/1/home'), $Busy, 'not displayed as empty') });
};

# Set the modification time of a directory to that of the clock of the program.
sub touch
{
    my($dir) = @_;

    utime(time, time, $dir) or die("Can't change the time of $dir: $!\n");
    return;
}

subtest 'deletion without a merge' => sub {
    my $home  = "$Top/pc/flux/1/fhome";
    my $clear = sub {
        unlink(glob("$home/attrib*")) or die("Can't remove the attributes: $!\n");
        touch($home);
        discard_cache();
    };
    my $list = sub { my $names; messages(sub { $names = names('/all/flux/1/home') }); $names };

    # Backup 1 is stored in full.
    create_flux();
    change_list({num => 1}, {num => 2});
    is($list->(), 'notes sub', 'before the deletion');
    $clear->();
    is($list->(), $Busy, 'not displayed as empty');
    $Elapsed += 3601;
    is($list->(), '', 'changed a long time ago');

    # Backup 1 consists of differences.
    SampleBackups::store($Bpc, 'flux', 2, {'' => {'' => {home => SampleBackups::directory()}}});
    change_backup(2, flux_home("2\n"));
    change_backup(1, flux_home("1\n"));
    change_list({num => 1, @Incr}, {num => 2});
    is(notes(1), "1\n", 'differences before the deletion');
    $clear->();
    is($list->(), $Busy, 'the contents of the next backup are not displayed');
    remove_tree($home);
    touch("$Top/pc/flux/1");
    $Elapsed += 10;
    is($list->(), $Busy, 'directory removed');
    remove_tree("$Top/pc/flux/1");
    $Elapsed += 10;
    is($list->(), $Busy, 'whole backup removed');

    # The list has been written in the same second. Its modification time includes fractions.
    change_backup(1, flux_home("1\n"));
    next_check();
    my $written = time + 0.9;
    Time::HiRes::utime($written, $written, "$Top/pc/flux/backups")
      or die("Can't change the time of the list: $!\n");
    is(names('/all/flux/1'), 'home', 'before the removal');
    remove_tree("$Top/pc/flux/1");
    is($list->(), $Busy, 'removed in the same second');

    # The attributes of hardlinked files are stored separately.
    create_flux();
    my @entry = (one => SampleBackups::file('', nlinks => 2, inode => 7));
    change_backup(1, flux_home("1\n", @entry));
    SampleBackups::store_inode('flux', 1, 7, SampleBackups::file("1\n", nlinks => 2, inode => 7));
    change_list({num => 1});
    is(contents('/all/flux/1/home/one'), "1\n", 'hardlinked file');
    change_list({num => 1});
    unlink(glob("$Top/pc/flux/1/inode/*/attrib*")) or die("Can't remove the attributes: $!\n");
    touch($_) foreach ( glob("$Top/pc/flux/1/inode/*") );
    discard_cache();
    messages(sub {
        is(attributes('/all/flux/1/home/one')->{error}, -EBUSY(), 'its attributes are removed');
    });
};

subtest 'missing backup' => sub {
    create_flux();
    SampleBackups::store($Bpc, 'flux', 2, {'' => {'' => {home => SampleBackups::directory()}}});
    change_backup(2, flux_home("2\n"));
    change_backup(1, flux_home("1\n"));
    change_list({num => 0, @Incr}, {num => 1, @Incr}, {num => 2});
    is(notes(0), "1\n", 'complete');
    rename("$Top/pc/flux/1", "$Top/pc/flux/moved") or die("Can't rename backup 1: $!\n");
    utime(time, time, "$Top/pc/flux") or die("Can't change a time: $!\n");
    discard_cache();
    messages(sub {
        is(names("/all/flux/$_"), $Busy, "backup $_, possibly deleted") foreach ( 0, 1 );
    });
    $Elapsed += 11;
    discard_cache();
    my $text = messages(sub {
        is(names("/all/flux/$_"), 'error ' . -EIO(), "backup $_") foreach ( 0, 1 );
    });
    like($text, qr{flux/1 does not exist}, 'message');
    is(notes(2), "2\n", 'later backup');
    is(names('/versions/flux/home/notes'), date(2), 'not included in /versions');

    # BackupPC removes the directory of a deleted backup before it updates the list.
    mkdir("$Top/pc/flux/0/refCnt") or die("Can't create a directory: $!\n");
    SampleBackups::write_text("$Top/pc/flux/0/refCnt/needFsck.del", '');
    change_backup(0, flux_home("1\n"));
    is(notes(0), "1\n", 'merged into the preceding backup');
    messages(sub { is(names('/all/flux/1'), $Busy, 'deleted backup') });
};

# BackupPC deletes a BackupPC 3 backup file by file, and then updates the list of backups.
subtest 'deletion of a BackupPC 3 backup' => sub {
    my $dir   = "$Top/pc/legacy";
    my @list  = map { {num => $_, version => '3.3.2'} } 0, 1;
    my $files = {map { $_ => {data => "$_\n"} } qw(one two)};
    SampleBackups::store_v3($Bpc, 'legacy', $_, '/', {
        ''     => {etc => {type => BPC_FTYPE_DIR}},
        '/etc' => $files,
    }) foreach ( 0, 1, 2 );
    sleep(0.02);
    SampleBackups::backups($Bpc, 'legacy', @list);
    add_host('legacy');
    my $busy = 'error ' . -EBUSY();
    is(names('/all/legacy/0/etc'), 'one two', 'before the deletion');
    unlink("$dir/0/f%2f/fetc/fone") or die("Can't remove a file: $!\n");
    touch("$dir/0/f%2f/fetc");
    discard_cache();
    messages(sub {
        is(names('/all/legacy/0/etc'), $busy, 'file removed');
        remove_tree("$dir/0/f%2f/fetc");
        touch("$dir/0/f%2f");
        discard_cache();
        is(names('/all/legacy/0/etc'), $busy, 'directory removed');
        remove_tree("$dir/0/f%2f");
        touch("$dir/0");
        discard_cache();
        is(names('/all/legacy/0'), $busy, 'share removed');
    });
    is(names('/all/legacy/1/etc'), 'one two', 'other backup');

    # An incremental backup requires the earlier backups of lower levels.
    SampleBackups::store_v3($Bpc, 'legacy', 3, '/', {
        ''     => {etc => {type => BPC_FTYPE_DIR}},
        '/etc' => {three => {data => "3\n"}},
    });
    my @levels = map { {num => $_, version => '3.3.2', type => 'incr', noFill => 1} } 2, 3;
    $_->{level} = 1 foreach ( @levels );
    sleep(0.02);
    SampleBackups::backups($Bpc, 'legacy', $list[1], @levels);
    next_check();
    is(names('/all/legacy/3/etc'), 'one three two', 'based on the full backup');
    my @required = required_backups(host_state('legacy'), host_state('legacy')->{backups}[2]);
    is_deeply([map { $_->{num} } @required], [3, 1], 'not based on a backup of the same level');
    unlink("$dir/1/f%2f/fetc/fone") or die("Can't remove a file: $!\n");
    touch("$dir/1/f%2f/fetc");
    discard_cache();
    messages(sub { is(names('/all/legacy/3/etc'), $busy, 'the full backup is being deleted') });
    SampleBackups::store_v3($Bpc, 'legacy', 1, '/', {'/etc' => $files});
    sleep(0.02);

    my @incr = (version => '3.3.2', type => 'incr', noFill => 1);
    SampleBackups::backups($Bpc, 'legacy', $list[1], {num => 2, level => 1, @incr});
    next_check();
    is(names('/all/legacy/2/etc'), 'one two', 'incremental backup');
    rename("$dir/1", "$dir/moved") or die("Can't rename a backup: $!\n");
    $Elapsed += 20;
    discard_cache();
    my $text = messages(sub {
        is(names('/all/legacy/2'), 'error ' . -EIO(), 'the full backup does not exist');
    });
    like($text, qr{legacy/1 does not exist}, 'message');
    SampleBackups::backups($Bpc, 'legacy', {num => 2, level => 1, @incr});
    next_check();
    $text = messages(sub {
        is(names('/all/legacy/2'), 'error ' . -EIO(), 'the full backup is not in the list');
    });
    like($text, qr/is based on a backup that is not in the list/, 'message');

    # With the setting IncrFill, BackupPC 3 stored incremental backups in full.
    SampleBackups::backups($Bpc, 'legacy', {num => 2, level => 1, @incr, noFill => 0});
    next_check();
    is(names('/all/legacy/2/etc'), 'one two', 'incremental backup that is stored in full');
};

subtest 'differences without a full backup' => sub {
    create_flux();
    change_backup(0, flux_home("0\n"));
    change_list({num => 0, @Incr});
    my $text = messages(sub {
        is(names("/all/flux/0$_"), 'error ' . -EIO(), "directory \"$_\"") foreach ( '', '/home' );
    });
    like($text, qr/backup 0 of flux is based on a backup that is not in the list/, 'message');
};

# The names in a private directory must not become visible while its parent directory is uncertain.
subtest 'permissions in /versions during a backup' => sub {
    my $store = sub {
        my($num, $mode, $text, @names) = @_;
        my $sub = SampleBackups::directory(mode => oct($mode));
        change_backup($num, flux_home($text, sub => $sub));
        change_backup($num, {home => {'/sub' => {map { $_ => SampleBackups::file('') } @names}}});
    };
    remove_tree("$Top/pc/flux");
    my $shares = {'' => {'' => {home => SampleBackups::directory()}}};
    SampleBackups::store($Bpc, 'flux', $_, $shares) foreach ( 0, 2 );
    $store->(0, '755', "0\n", 'public');
    $store->(2, '700', "2\n", 'public', 'secret');
    mkdir("$Top/pc/flux/1") or die("Can't create backup 1: $!\n");
    my $old = CORE::time() - 1000;
    finddepth(sub { utime($old, $old, $_) or die("Can't change the time of $_: $!\n") },
        "$Top/pc/flux/2");
    my @list = ({num => 0}, {num => 1, @Incr});
    change_list(@list, {num => 2, type => 'active', startTime => CORE::time()});
    my $sub = '/versions/flux/home/sub';
    is(attributes($sub)->{mode}, S_IFDIR | oct('700'), 'directory that is not changing');
    change_backup(2, flux_home("3\n", sub => SampleBackups::directory(mode => oct('700'))));
    messages(sub {
        is(names('/all/flux/1/home'), $Busy, 'the parent directory is uncertain');
        is(attributes($sub)->{mode}, S_IFDIR | oct('700'), 'the permissions still apply');
        is(names($sub), 'public secret', 'contents');
    });
};

# BackupPC_backupDelete removes parts of a backup without changing the list of backups, and then
# updates the reference counts.
subtest 'deletion of a part of a backup' => sub {
    create_flux();
    is(names('/all/flux/1/home'), 'notes sub', 'before the deletion');
    my $home = "$Top/pc/flux/1/fhome";
    unlink(glob("$home/attrib*")) or die("Can't remove the attributes: $!\n");
    SampleBackups::store($Bpc, 'flux', 1, {home => {'' => {sub => SampleBackups::directory()}}});
    mkdir("$Top/pc/flux/refCnt") or die("Can't create a directory: $!\n");
    next_check();
    is(names('/all/flux/1/home'), 'sub', 'after the deletion');

    # The deletion is indicated in the backup itself. As it is stored in full, nothing else can be
    # the reason for this.
    create_flux();
    change_list({num => 1});
    start_deletion(1);
    unlink(glob("$home/attrib*")) or die("Can't remove the attributes: $!\n");
    touch($home);
    discard_cache();
    messages(sub { is(names('/all/flux/1/home'), $Busy, 'during the deletion') });
};

subtest 'copy of the latest backup' => sub {
    my %time = (startTime => 1_700_000_000, endTime => 1_700_000_100);
    change_list({num => 1}, {num => 2, startTime => $time{startTime}});
    is(target('/latest/flux'), '../all/flux/2', 'two backups');
    change_list({num => 1, %time}, {num => 2, %time});
    is(target('/latest/flux'), '../all/flux/1', 'the copy for the next backup is ignored');
    change_list({num => 1}, {num => 2, type => 'active'});
    is(target('/latest/flux'), '../all/flux/1', 'a backup in progress is ignored');
};

subtest 'unreadable list of hosts' => sub {
    plan(skip_all => 'root can read all files') if ( $> == 0 );
    my $hosts = "$Top/conf/hosts";
    sleep(0.02);    # the times of consecutive changes differ
    chmod(0, $hosts) or die("Can't change the mode of $hosts: $!\n");
    next_check();
    like(messages(sub { is(names('/all'), 'error ' . -EIO(), 'not displayed as empty') }),
        qr/can't read the list of hosts/, 'message');
    chmod(oct('644'), $hosts) or die("Can't restore the mode of $hosts: $!\n");
    next_check();
    like(names('/all'), qr/^alpha /, 'accessible again');
};

subtest 'missing list of backups' => sub {
    my $error = 'error ' . -EIO();
    create_flux();
    unlink(glob("$Top/pc/flux/backups*")) or die("Can't remove the list of backups: $!\n");
    next_check();
    my $text = messages(sub {
        is(names('/all/flux'), $error, 'host with backups');
        rename("$Top/pc", "$Top/away") or die("Can't rename a directory: $!\n");
        next_check();
        is(names('/all/alpha'), $error, 'data directory missing');
        rename("$Top/away", "$Top/pc") or die("Can't rename a directory: $!\n");
    });
    like($text, qr/can't read the list of backups of flux: .*: No such file/, 'message');
    create_flux();
    is(names('/all/flux'), '0 1 latest oldest', 'accessible again');
    is(names('/all/empty'), '', 'host without backups');
};

subtest 'missing list of shares' => sub {
    my $error = 'error ' . -EIO();
    my $text  = messages(sub {
        is(names('/all/damaged/0'), 'home', 'intact backup');
        is(names('/all/damaged/1'), $error, 'incremental backup based on a damaged backup');
        is(names('/all/damaged/2'), $error, 'damaged backup');
        is(names('/all/damaged/3'), '',     'empty backup');
        is(names('/versions/damaged/home/notes'), date(0), 'versions in the intact backup');
    });
    like($text, qr/the list of shares is missing from backup $_ of damaged/, "message, backup $_")
      foreach ( 1, 2 );
};

subtest 'time after January 2038' => sub {
    is_deeply(attributes('/all/special/1/home/late')->{mtime}, [2**32 + 7, 0], 'not truncated');
};

subtest 'unreadable list of backups' => sub {
    plan(skip_all => 'root can read all files') if ( $> == 0 );
    my $list   = "$Top/pc/locked/backups";
    my $denied = 'error ' . -EACCES();
    sleep(0.02);    # the times of consecutive changes differ
    my $text = messages(sub {
        foreach my $locked ( $list, "$Top/pc/locked" ) {
            my $mode = (stat($locked))[2] & oct('7777');
            chmod(0, $locked) or die("Can't change the mode of $locked: $!\n");
            next_check();
            is(names("/$_/locked"), $denied, "/$_, no access to $locked")
              foreach ( qw(all versions) );
            is(attributes('/all/locked/0')->{error}, -EACCES(), 'backup');
            ok(attributes('/all/locked')->{mode}, 'the host itself is displayed');
            unlike(names('/latest'), qr/locked/, 'no latest backup');
            like(names('/latest'),   qr/alpha/,  'other hosts remain accessible');
            chmod($mode, $locked) or die("Can't restore the mode of $locked: $!\n");
            next_check();
            like(names('/all/locked'), qr/^0 /, 'accessible again without a new mount');
        }
    });
    my @messages = split(/\n/, $text);
    is(scalar(@messages), 1, 'logged once');
    like($messages[0], qr/can't read the list of backups of locked: /, 'message');
    is(names('/all/empty'), '', 'a host without backups is empty');
};

subtest 'damaged list of backups' => sub {
    my $list = "$Top/pc/locked/backups";
    my $text = read_text($list);
    my $log  = messages(sub {
        SampleBackups::write_text($list, "\0" x 100);
        next_check();
        is(names("/$_/locked"), 'error ' . -EIO(), "/$_") foreach ( qw(all all-by-time versions) );
        unlike(names('/latest'), qr/locked/, 'no latest backup');
    });
    like($log, qr/the list of backups of locked is damaged: /, 'message');
    SampleBackups::write_text($list, '');
    next_check();
    is(names('/all/locked'), '', 'an empty list is valid');
    SampleBackups::write_text($list, $text);
    next_check();
    like(names('/all/locked'), qr/^0 /, 'accessible again without a new mount');
};

subtest 'errors' => sub {
    my $kernel = SampleBackups::file("kernel\n");
    unlink($Bpc->MD52Path($kernel->{digest}, $kernel->{compress}))
      or die("Can't remove the pool file: $!\n");
    my $text = messages(sub {
        is(contents('/all/alpha/0/boot/kernel'), 'error ' . -EIO(), 'missing pool file');
    });
    like($text, qr/can't open .*: No such file/, 'message');
    is(contents('/all/alpha/0/etc/fstab'), "version 1\n", 'other files remain accessible');
    is(scalar($Fuse{mkdir}->('/x', 0)), -EROFS(), 'modifications rejected');
};

subtest 'backups with the same start time' => sub {
    my $date = strftime('%Y-%m-%dT%H:%M:%S', localtime($Start));
    my $dir  = '/all-by-time/special';
    is(names($dir), "$date ${date}_ latest oldest", 'names');
    is(target("$dir/$date"),    '../../all/special/0', 'first');
    is(target("$dir/${date}_"), '../../all/special/1', 'second');
    is(target("$dir/latest"),   "${date}_",            'latest');
    is(target("/versions/special/home/linked/${date}_"), '../../../../all/special/1/home/linked',
        'same name in /versions');
};

subtest 'damaged directories and files' => sub {
    my $home  = '/all/special/1/home';
    my $error = 'error ' . -EIO();
    my $text  = messages(sub {
        foreach my $attempt ( 1, 2 ) {
            is(names("$home/damaged"), $error, "unreadable list of files, attempt $attempt");
            is(names('/all/special/0/home/damaged'), $error,
                "incremental backup based on it, attempt $attempt");
        }
        is(names('/versions/special/home/damaged'), '', 'versions remain accessible');
        is(names("$home/incomplete"),     '',                   'missing list of files');
        is(names("$home/incomplete/sub"), 'error ' . -ESTALE(), 'directory below it');
        is(contents("$home/absent"), $error, 'file without stored contents');
        is(contents('/all/special/0/home/absent'), $error, 'the same in an incremental backup');
    });
    like($text, qr{can't read the attributes of .*/fdamaged$}m, 'message, unreadable list');
    like($text, qr{the list of files is missing from .*/fincomplete,}, 'message, missing list');
    like($text, qr/does not include the contents of this file \(5 bytes\)/, 'message, file');
};

subtest 'long symlink' => sub {
    my %targets = (long => 'x' x 65_536, longer => 'x' x 65_537);
    SampleBackups::store($Bpc, 'links', 0, {
        ''   => {'' => {home => SampleBackups::directory()}},
        home => {'' => {map { $_ => SampleBackups::symlink_to($targets{$_}) } keys(%targets)}},
    });
    SampleBackups::backups($Bpc, 'links', {num => 0});
    add_host('links');
    messages(sub {
        ok(target('/all/links/0/home/long') eq $targets{long}, 'maximum length');
        is(target('/all/links/0/home/longer'), -EIO(), 'not shortened');
    });
};

# The entry of a hardlinked file in a directory can contain the digest of previous contents.
# The attributes that are stored by inode number replace those in the directory.
subtest 'attributes of a hardlinked file' => sub {
    my %link = (nlinks => 2, inode => 7);
    SampleBackups::store($Bpc, 'inodes', 0, {
        ''   => {'' => {home => SampleBackups::directory()}},
        home => {'' => {one => SampleBackups::file("1\n", %link, xattr => {'user.old' => 1})}},
    });
    SampleBackups::store_inode('inodes', 0, 7,
        SampleBackups::file("1\n", %link, uid => 77, mode => oct('600')));
    SampleBackups::backups($Bpc, 'inodes', {num => 0});
    add_host('inodes');
    my $one = attributes('/all/inodes/0/home/one');
    is($one->{uid},  77,                    'owner');
    is($one->{mode}, S_IFREG | oct('600'), 'permissions');
    is_deeply([$Fuse{listxattr}->('/all/inodes/0/home/one')], [0], 'no extended attributes');
};

subtest 'file types and sizes' => sub {
    my %types = (block => BPC_FTYPE_BLOCKDEV, fifo => BPC_FTYPE_FIFO);
    my %files = map { $_ => SampleBackups::file('8,1', type => $types{$_}) } keys(%types);
    SampleBackups::store($Bpc, 'types', 0, {
        ''   => {'' => {home => SampleBackups::directory()}},
        home => {'' => {%files, odd => SampleBackups::file('x' x 513)}},
    });
    SampleBackups::backups($Bpc, 'types', {num => 0, type => 'partial'});
    add_host('types');
    my $home = '/all/types/0/home';
    ok(S_ISBLK(attributes("$home/block")->{mode}), 'block device');
    ok(S_ISFIFO(attributes("$home/fifo")->{mode}), 'named pipe');
    is(($Fuse{getattr}->("$home/odd"))[12], 2, 'number of blocks');

    my $date = names('/versions/types/home/odd');
    is(attributes("/versions/types/home/odd/$date")->{mtime},
        attributes("$home/odd")->{mtime}, 'modification time in /versions');
    is(attributes('/versions/types/home/odd')->{mtime},
        attributes("$home/odd")->{mtime}, 'modification time of the name');

    # BackupPC can continue a partial backup.
    my $backup = host_state('types')->{backups}[0];
    ok(!$backup->{isStable} && can_change($backup), 'a partial backup can change');
};

subtest 'damaged attributes of a hardlinked file' => sub {
    my %link = (nlinks => 2, inode => 7);
    SampleBackups::store($Bpc, 'linked', 0, {
        ''   => {'' => {home => SampleBackups::directory()}},
        home => {'' => {one => SampleBackups::file("previous\n", %link)}},
    });
    SampleBackups::store_inode('linked', 0, 7, SampleBackups::file("current\n", %link));
    SampleBackups::backups($Bpc, 'linked', {num => 0});
    add_host('linked');
    my $file = '/all/linked/0/home/one';
    is(contents($file), "current\n", 'intact');

    my($attrib) = glob("$Top/pc/linked/0/inode/*/attrib*");
    my($digest) = $attrib =~ /_([0-9a-f]+)$/ or die("Unexpected format of $attrib\n");
    SampleBackups::damage_checksum(
        $Bpc->MD52Path(pack('H*', $digest), SampleBackups::COMPRESS));
    SampleBackups::backups($Bpc, 'linked', {num => 0, endTime => 1});
    discard_cache();
    messages(sub {
        is(contents($file), 'error ' . -EIO(), 'previous contents are not displayed');
        is(scalar($Fuse{getxattr}->($file, 'user.backuppc.md5')), -ENODATA(), 'checksum');
        unlink($attrib) or die("Can't remove $attrib: $!\n");
        SampleBackups::backups($Bpc, 'linked', {num => 0, endTime => 2});
        $Elapsed += 7200;    # the removal is not part of a deletion
        discard_cache();
        is(contents($file), 'error ' . -EIO(), 'missing attributes');

        # Backup 0 is stored as differences from backup 1, which contains the same inode.
        my $later = SampleBackups::file("later\n", %link);
        SampleBackups::store($Bpc, 'linked', 1, {
            ''   => {'' => {home => SampleBackups::directory()}},
            home => {'' => {one => $later}},
        });
        SampleBackups::store_inode('linked', $_->[0], 7, $_->[1])
          foreach ( [0, SampleBackups::file("first\n", %link)], [1, $later] );
        unlink(glob("$Top/pc/linked/0/fhome/attrib*")) or die("Can't remove a file: $!\n");
        my %first = (num => 0, noFill => 1, type => 'incr');
        SampleBackups::backups($Bpc, 'linked', {%first}, {num => 1});
        discard_cache();
        is(contents($file), "first\n", 'stored as differences');
        ($attrib) = glob("$Top/pc/linked/0/inode/*/attrib*");
        ($digest) = $attrib =~ /_([0-9a-f]+)$/ or die("Unexpected format of $attrib\n");
        SampleBackups::damage_checksum(
            $Bpc->MD52Path(pack('H*', $digest), SampleBackups::COMPRESS));
        SampleBackups::backups($Bpc, 'linked', {%first, endTime => 3}, {num => 1});
        discard_cache();
        is(contents($file), 'error ' . -EIO(), 'contents of the next backup are not displayed');
        SampleBackups::store_inode('linked', 0, 7, SampleBackups::file("first\n", %link));
        $Elapsed += 10;
        is(contents($file), "first\n", 'repaired');
        next_check();
        names('/');    # logs the messages of the library
    });
};

subtest 'damaged contents' => sub {
    my $home = '/all/special/1/home';
    is(read_all("$home/intact"), $Long{intact}{size}, 'intact file');
    my $text = messages(sub {
        is(read_all("$home/$_"), 'error ' . -EIO(), "$_ file") foreach ( qw(short corrupt) );
        is(contents("$home/$_", 10, $Long{$_}{size} - 10), -EIO(), "$_ file, read at the end")
          foreach ( qw(short corrupt) );
        is(contents("$home/checksum"), -EIO(), 'wrong checksum');
        is(names("/all/special/$_/home/invalid"), 'error ' . -EIO(),
            "invalid list of files, backup $_")
          foreach ( 0, 1 );
    });
    like($text, qr{\Q$home/$_\E}, "message, $_ file") foreach ( qw(short corrupt) );
    messages(sub {
        is(target("$home/$_"), -EIO(), "$_ symlink") foreach ( qw(emptied replaced) );
        is(attributes("$home/device")->{error}, -EIO(), 'device file');

        # The library does not always set an error code.
        no warnings 'redefine';
        local *BackupPC::XS::FileZIO::open = sub { $! = 0; return };
        is(target("$home/target"),    -EIO(), 'symlink that cannot be opened');
        is(contents("$home/notes"), 'error ' . -EIO(), 'file that cannot be opened');
    });
    is(target("$home/target"), 'target', 'intact symlink');
    messages(sub {
        is(contents("$home/longer"), -EIO(), 'contents that are longer than recorded');
        is(contents("$home/longer", 6), -EIO(), 'the same, read up to the recorded size');
        is(contents("$home/zero"), 'error ' . -EIO(), 'contents of a file with the size 0');
    });
    is(contents("$home/intact", 10, $Long{intact}{size}), '', 'read at the end of an intact file');
};

subtest 'unreadable directories' => sub {
    plan(skip_all => 'root can read all files') if ( $> == 0 );
    foreach my $case ( ['special/1', '/fhome/fprivate', '/home/private'],
                       ['special/0', '/fhome/fprivate', '/home/private'],
                       ['alpha/1',   '',                ''],
                       ['old/0',     '/f%2f/fetc',      '/etc'],
                       ['old/1',     '/f%2f/fetc',      '/etc'] ) {
        my($backup, $stored, $path) = @$case;
        my $dir = "$Top/pc/$backup$stored";
        discard_cache();
        my $mode = (stat($dir))[2] & oct('7777');
        chmod(0, $dir) or die("Can't change the mode of $dir: $!\n");
        my $text = messages(sub {
            foreach my $attempt ( 1, 2 ) {
                is(names("/all/$backup$path"), 'error ' . -EIO(),
                    "/all/$backup$path, attempt $attempt");
            }
        });
        like($text, qr{can't read .*\Q$backup\E}, 'message');
        chmod($mode, $dir) or die("Can't restore the mode of $dir: $!\n");
        like(names("/all/$backup$path"), qr/notes|home|fstab/, 'accessible again');
    }
};

subtest 'backups are not modified' => sub {
    foreach my $name ( qw(blank compressed) ) {
        is(names("/all/special/$_/home/$name"), '', "empty attrib file, $name, backup $_")
          foreach ( 0, 1 );
        ok(-f "$Data/1/fhome/f$name/attrib",    'attrib file retained');
        ok(!-e "$Data/1/fhome/f$name/attrib_0", 'no new file');
    }
};

subtest 'extended attributes' => sub {
    my $md5 = sub { return scalar($Fuse{getxattr}->($_[0], 'user.backuppc.md5')) };
    is($md5->('/all/alpha/0/etc/fstab'),       md5_hex("version 1\n"), 'checksum');
    is($md5->('/all/alpha/2/home/notes'),      md5_hex("one\n"),       'incremental backup');
    is($md5->('/all/alpha/0/etc/empty'),       md5_hex(''),            'empty file');
    is($md5->('/all/special/1/home/absent'),   -ENODATA(),             'unknown checksum');
    is($md5->('/all/alpha/0/etc'),             -ENODATA(),             'directory');
    is($md5->('/latest/alpha'),                -ENODATA(),             'virtual symlink');
    is($md5->('/all/special/1/home/lost'),     -ENODATA(),             'missing attributes');
    is_deeply([$Fuse{listxattr}->('/all/alpha/0/etc/fstab')], [0], 'not listed');
    is($md5->('/all/special/1/home/labeled'), 'stored', 'stored attribute with the same name');
    is_deeply(
        [$Fuse{listxattr}->('/all/special/1/home/labeled')],
        [has_selinux() ? () : 'security.selinux', 'user.backuppc.md5', 0],
        'SELinux label is listed only if the kernel does not replace it',
    );

    is_deeply([$Fuse{listxattr}->('/all/special/1/home/acl')], ['system.posix_acl_access', 0],
        'converted ACL listed instead of the stored one');
    my $acl = $Fuse{getxattr}->('/all/special/1/home/acl', 'system.posix_acl_access');
    is_deeply(
        [unpack('V (vvV)*', $acl)],
        [2, 1, 6, 0xFFFFFFFF, 2, 4, 1234, 4, 4, 0xFFFFFFFF, 16, 4, 0xFFFFFFFF, 32, 0, 0xFFFFFFFF],
        'ACL of a tar backup with a numeric ID',
    );
    is($Fuse{getxattr}->('/all/special/1/home/acl', 'user.gtar.%aacl'), -ENODATA(),
        'stored ACL unavailable under a name that is not listed');
};

# The BackupPC library can crash when it reads damaged attributes. The program must detect the
# damage before. Each case is executed in a separate process.
subtest 'damaged attributes' => sub {
    my %files = map { ("file $_" => SampleBackups::file("$_\n")) } 1 .. 40;
    SampleBackups::store($Bpc, 'special', 1, {fragile => {'' => \%files}});
    my $state = host_state('special');
    my($backup) = grep { $_->{num} == 1 } @{$state->{backups}};
    my($attrib) = glob("$Data/1/ffragile/attrib_*");
    my($digest) = $attrib =~ /_([0-9a-f]+)$/ or die("Unexpected format of $attrib\n");
    my $file = $Bpc->MD52Path(pack('H*', $digest), SampleBackups::COMPRESS);
    my $good = read_text($file);
    chmod(oct('644'), $file) or die("Can't change the mode of $file: $!\n");

    my %results;
    for ( my $i = 0 ; $i < length($good) ; $i += 7 ) {
        my $bad = $good;
        substr($bad, $i, 1) ^= chr(1 << ($i % 8));
        SampleBackups::write_text($file, $bad);
        my $child = fork() // die("Can't fork: $!\n");
        if ( !$child ) {
            open(STDERR, '>', '/dev/null');
            POSIX::_exit(eval { read_attributes($backup, 'ffragile') } ? 1 : 0);
        }
        waitpid($child, 0);
        $results{$?}++;
    }
    SampleBackups::write_text($file, $good);
    is_deeply([grep { $_ & 127 } keys(%results)], [], 'no crash');

    # A few bits of compressed data, for example in the header, do not affect the contents.
    cmp_ok($results{0}, '>', 20 * ($results{256} || 0), 'damage detected');
    is(keys(%{read_attributes($backup, 'ffragile')->{entries}}), 40, 'undamaged attributes');
};

# The attributes of BackupPC 3 backups, in their original format and after the conversion with
# BackupPC_migrateV3toV4, which does not change the version in the list of backups.
subtest 'damaged attributes of BackupPC 3 backups' => sub {
    my $error = 'error ' . -EIO();
    my @old   = (version => '3.3.2');
    SampleBackups::store_v3($Bpc, 'original', 0, 'home', {
        ''      => {secret => {mode => oct('600'), data => "secret\n"}},
        '/link' => {hard => {type => BPC_FTYPE_HARDLINK, data => 'secret'}},
    });
    SampleBackups::store($Bpc, 'converted', 0, {
        ''   => {'' => {home => SampleBackups::directory()}},
        home => {'' => {map { ("file $_" => SampleBackups::file("$_\n")) } 1 .. 40}},
    });
    foreach my $host ( qw(original converted) ) {
        SampleBackups::backups($Bpc, $host, {num => 0, @old});
        add_host($host);
    }
    is(attributes("/all/original/0/home/$_")->{mode}, S_IFREG | oct('600'), "intact, $_")
      foreach ( qw(secret link/hard) );
    is(contents('/all/converted/0/home/file 7'), "7\n", 'intact, converted');

    foreach my $contents ( 'damaged', '' ) {
        SampleBackups::write_compressed("$Top/pc/original/0/fhome/attrib", $contents);
        discard_cache();
        messages(sub {
            is(names('/all/original/0/home'), $error, "contents \"$contents\"");
            is(attributes('/all/original/0/home/link/hard')->{error}, -EIO(),
                'hardlink to a file in this directory');
        });
    }
    my($attrib) = glob("$Top/pc/converted/0/fhome/attrib_*");
    my($digest) = $attrib =~ /_([0-9a-f]+)$/ or die("Unexpected format of $attrib\n");
    my $pool = $Bpc->MD52Path(pack('H*', $digest), SampleBackups::COMPRESS);
    SampleBackups::damage_checksum($pool);
    discard_cache();
    messages(sub {
        is(names('/all/converted/0/home'), $error, 'converted');
        unlink($pool) or die("Can't remove $pool: $!\n");
        discard_cache();
        is(names('/all/converted/0/home'), $error, 'converted, attributes missing');
    });
};

# Early versions of BackupPC 4 stored the digest in a file called attrib instead of in its name.
subtest 'attrib file that contains the digest' => sub {
    BackupPC::XS::Attrib::backwardCompat(1, 1);
    SampleBackups::store($Bpc, 'early', 0, {
        ''   => {'' => {home => SampleBackups::directory()}},
        home => {'' => {map { ("file $_" => SampleBackups::file("$_\n")) } 1 .. 40}},
    });
    SampleBackups::backups($Bpc, 'early', {num => 0});
    add_host('early');
    my $home = "$Top/pc/early/0/fhome";
    ok(-s "$home/attrib", 'format');
    is(scalar(split(/ file/, names('/all/early/0/home'))), 40, 'contents');

    foreach my $compress ( 0, SampleBackups::COMPRESS ) {
        my $dir    = "$Top/format $compress";
        my $attrib = BackupPC::XS::Attrib::new($compress);
        mkdir($dir) or die("Can't create $dir: $!\n");
        $attrib->set("file $_", {type => BPC_FTYPE_FILE, mtime => $_}) foreach ( 1 .. 40 );
        $attrib->write($dir, 'attrib', '', BackupPC::XS::DeltaRefCnt::new($dir));
        is((find_attrib($dir, 'attrib'))[1], unpack('H*', $attrib->digest()),
            "digest, compression level $compress");
    }

    my(undef, $digest) = find_attrib($home, 'attrib');
    my $pool = $Bpc->MD52Path(pack('H*', $digest), SampleBackups::COMPRESS);
    SampleBackups::damage_checksum($pool);
    discard_cache();
    BackupPC::XS::Attrib::backwardCompat(0, 1);
    messages(sub {
        is(names('/all/early/0/home'), 'error ' . -EIO(), 'damaged attributes');
        next_check();
        names('/');    # logs the messages of the library
    });
};

subtest 'position after a read error' => sub {
    my $path = '/all/special/1/home/corrupt';
    my $size = $Long{corrupt}{size};
    messages(sub {
        my($status, $handle) = open_file($path);
        is($Fuse{read}->($path, $size, 0, $handle), -EIO(), 'error');
        is($handle->{position}, 0, 'the next read starts at the beginning');
        is($Fuse{read}->($path, 8, 0, $handle), "corrupt\n", 'the intact part can be read');
        $Fuse{release}->($path, 0, $handle);
    });
};

subtest 'backup in progress' => sub {
    my $store = sub {
        my(@names) = @_;
        unlink(glob("$Top/pc/unfinished/1/fhome/attrib*"));
        SampleBackups::store($Bpc, 'unfinished', 1, {
            ''   => {'' => {home => SampleBackups::directory()}},
            home => {'' => {map { $_ => SampleBackups::file("$_\n") } @names}},
        });
    };
    $store->('one');
    SampleBackups::backups(
        $Bpc, 'unfinished', {num => 0, type => 'partial'}, {num => 1, type => 'active'});
    next_check();
    is(names('/all/unfinished/1/home'), 'one', 'first files');
    $store->('one', 'two');
    next_check();
    is(names('/all/unfinished/1/home'), 'one', 'cached');
    $Elapsed += 10;
    is(names('/all/unfinished/1/home'), 'one two', 'reloaded after some time');
};

subtest 'clock is set back' => sub {
    my $store = sub {
        unlink(glob("$Top/pc/clock/0/fhome/attrib*"));
        SampleBackups::store($Bpc, 'clock', 0, {
            ''   => {'' => {home => SampleBackups::directory()}},
            home => {'' => {map { $_ => SampleBackups::file('') } @_}},
        });
    };
    $store->('one');
    SampleBackups::backups($Bpc, 'clock', {num => 0, type => 'active'});
    add_host('clock');
    is(names('/all/clock/0/home'), 'one', 'backup in progress');
    $store->('one', 'two');
    $Elapsed -= 86400;
    is(names('/all/clock/0/home'), 'one two', 'loaded again');
    $Elapsed += 86400;
};

subtest 'size of a cache' => sub {
    my $limit = 10;
    my $cache = new_cache(\$limit);
    remember($cache, $_, \"value $_", 1) foreach ( 1 .. 100 );
    my @found = grep { cached($cache, $_) } 1 .. 100;
    ok(@found >= 5 && @found <= 10, 'limited');
    is(${cached($cache, 100)}, 'value 100', 'the latest value is retained');
};

subtest 'deep directories' => sub {
    my $depth = 130;
    my %tree  = map { ('/d' x $_ => {d => SampleBackups::directory()}) } 0 .. $depth - 1;
    $tree{'/d' x $depth} = {notes => SampleBackups::file("deep\n")};
    SampleBackups::store($Bpc, 'deep', 0, {
        ''   => {'' => {home => SampleBackups::directory()}},
        home => \%tree,
    });
    SampleBackups::backups($Bpc, 'deep', {num => 0});
    add_host('deep');
    my @warnings;
    local $SIG{__WARN__} = sub { push(@warnings, @_) };
    is(names('/all/deep/0/home' . '/d' x $depth), 'notes', 'contents');
    is("@warnings", '', 'no warnings');
};

subtest 'shared entries' => sub {
    my $list = sub { return get_directory("/all/shared/$_[0]/home")->{entries} };
    my $home = {''   => {'' => {home => SampleBackups::directory()}}};
    SampleBackups::store($Bpc, 'shared', $_, $home) foreach ( 0 .. 3 );
    SampleBackups::store($Bpc, 'shared', 3, {home => {'' => {one => SampleBackups::file("3\n")}}});
    SampleBackups::store($Bpc, 'shared', 1, {home => {'' => {two => SampleBackups::file("1\n")}}});
    my @incremental = (noFill => 1, type => 'incr');
    SampleBackups::backups(
        $Bpc, 'shared', (map { {num => $_, @incremental} } 0 .. 2), {num => 3});
    add_host('shared');
    is(names("/all/shared/$_/home"), $_ < 2 ? 'one two' : 'one', "backup $_") foreach ( 0 .. 3 );
    is($list->(2), $list->(3), 'identical directories share their entries');
    is(get_directory('/all/shared/2/home')->{size}, 1, 'shared entries are counted once');
    is(names('/versions/shared/home/one'), date(0), 'versions of an unchanged file');
    is(names('/versions/shared/home'), 'one two', 'names of all backups');
};

subtest 'encoded names' => sub {
    foreach my $case ( ['', ''], ['/', ''], ['home', '/a/b'], ['/x%y', "/50%/two\nlines/\r/f"] ) {
        my($share, $path) = @$case;
        is(stored_location($share, $path),
            $Bpc->fileNameEltMangle($share) . $Bpc->fileNameMangle($path), 'same as BackupPC');
    }
};

subtest 'ACL masks' => sub {
    # The ACL "user::rw-,user:2001:rwx,group::r--,other::---". Rsync stores the mask of one file for
    # several files.
    my $stored = pack('V*', 0x80, 4, 5, 0x80, 2001, 0x80000007);
    my $no_id  = 0xFFFFFFFF;
    foreach my $mask ( 5, 7 ) {
        my $entry = {mode => oct('600') | $mask << 3, xattr => {'user.rsync.%aacl' => $stored}};
        my(undef, @acl) = unpack('V (vvV)*', kernel_acls($entry)->{'system.posix_acl_access'});
        is_deeply(
            \@acl,
            [1, 6, $no_id, 2, 7, 2001, 4, 4, $no_id, 16, $mask, $no_id, 32, 0, $no_id],
            "mask $mask",
        );
    }
    my $setgid = kernel_acls({mode => oct('2000'), xattr => {'user.rsync.%aacl' => $stored}});
    is((unpack('V (vvV)*', $setgid->{'system.posix_acl_access'}))[10], 16, 'mask with setgid bit');
    my $default = pack('V*', 7, 5, 4, 0, 2001, 0x80000007);
    my $acls    = kernel_acls({mode => oct('777'), xattr => {'user.rsync.%dacl' => $default}});
    my(undef, @acl) = unpack('V (vvV)*', $acls->{'system.posix_acl_default'});
    is($acl[10], 4, 'mask of a default ACL');
    $acls = kernel_acls({mode => oct('755'), xattr => {'user.gtar.%dacl' => $Acl}});
    is_deeply([keys(%$acls)], ['system.posix_acl_default'], 'default ACL stored by tar');
};

subtest 'names in ACLs' => sub {
    my $text = "user::rw-\nuser:known:r--\nuser:unknown:r--\ngroup::r--\nother::---";
    my $log  = messages(sub {
        foreach my $attempt ( 1, 2 ) {
            my @ids = map { $_->[0] == 2 ? $_->[2] : () } acl_from_text($text);
            is("@ids", '2001', "ID of the user, unknown user left out, attempt $attempt");
        }
        my @groups = map { $_->[0] == 8 ? $_->[2] : () } acl_from_text("group:known:r--\n$text");
        is("@groups", '3001', 'ID of the group');
        foreach my $id ( 'x', '-1', 0xFFFFFFFF, '' ) {
            my @acl = acl_from_text("user::rw-\nuser:other:rwx:$id\nother::---");
            is(scalar(@acl), 2, "entry with the ID '$id' left out");
        }
    });
    like($log, qr/no valid ID for user $_$/m, "message, $_") foreach ( qw(unknown other) );
    is_deeply([@Queries{qw(known unknown)}], [1, 1], 'each name is looked up once');
};

subtest 'number of open files' => sub {
    my $fstab = '/all/alpha/0/etc/fstab';
    my $limit = POSIX::sysconf(POSIX::_SC_OPEN_MAX());
    plan(skip_all => 'the limit is too high for a test') if ( $limit > 5000 );
    my($status, @handles);
    while ( @handles <= $limit ) {
        ($status, my $handle) = open_file($fstab);
        last if ( $status );
        push(@handles, $handle);
    }
    is($status, -EMFILE(), 'limited');
    is(names('/all/overlap/0/home'), 'both both_ one two', 'directories remain accessible');
    $Fuse{release}->($fstab, 0, $_) foreach ( @handles );
    is(contents($fstab), "version 1\n", 'files can be opened again');
};

subtest 'pool is not modified' => sub {
    no warnings 'redefine';
    local *BackupPC::XS::AttribCache::new = sub { die("the cache for writing is used\n") };
    discard_cache();
    foreach my $path ( '/all/alpha/0/etc/one', map { "/all/special/$_/home/linked" } 0, 1 ) {
        is(attributes($path)->{nlink}, 2, "attributes of a hardlinked file, $path");
    }
};

subtest 'repeated messages' => sub {
    my $text = messages(sub { log_error($_) foreach ( 'first', 'second', 'first' ) });
    is($text =~ s/first//g, 1, 'logged once');
    $text = messages(sub { log_error($_) foreach ( 'again', 1 .. 1000, 'again' ) });
    is($text =~ s/again//g, 2, 'the number of remembered messages is limited');
    $text = messages(sub { log_error("name\nother message\e") });
    like($text, qr/: name\\x0Aother message\\x1B\n\z/, 'control characters are replaced');

    no warnings 'redefine';
    local *BackupPC::XS::Lib::logMsgGet = sub { return ['library message'] };
    next_check();
    $text = messages(sub { names('/') });
    like($text, qr/: library message$/m, 'message of the BackupPC library');
};

subtest 'selection of hosts' => sub {
    local @ARGV = ('--hosts', 'Alp*,hidden', '--hosts', 'empt?', $Top);
    parse_command_line();
    my @selected = grep { is_selected($_) } qw(al alp alpha beta empt empty hidden);
    is("@selected", 'alp alpha empty',
        'wildcards, and exclusion of an included host');
    like($Warnings, qr/^\S+ warning: there is no host called none\n\z/,
        'warning for unknown names');
};

subtest 'location of the data' => sub {
    # The configuration refers to a location that differs from the specified one.
    my $copy = SampleBackups::create();
    SampleBackups::write_text("$copy/conf/config.pl",
        "\$Conf{Language} = 'en';\n\$Conf{TopDir} = '/nonexistent';\n"
          . "\$Conf{HardLinkMax} = 12345;\n1;\n");
    local @ARGV = ('--topdir', $copy, '--config-dir', "$copy/conf", $Top);
    parse_command_line();
    my $bpc = open_backuppc();
    is($bpc->TopDir(),  $copy,        '--topdir');
    is($bpc->ConfDir(), "$copy/conf", '--config-dir');
    is($bpc->{Conf}{HardLinkMax}, 12345, 'settings');
    like($bpc->MD52Path('0' x 16, 3), qr{^\Q$copy\E/cpool/}, 'pool');
    my @hosts = sort(grep { $_ ne 'hidden' } keys(%{$bpc->HostInfoRead()}));
    is("@hosts", $Hosts, 'hosts');
    rmdir("$copy/pc") or die("Can't remove $copy/pc: $!\n");
    ok(!eval { open_backuppc(); 1 }, 'directory without backups rejected');
    @ARGV = ('--topdir', "$copy/none", $Top);
    my $text = messages(sub {
        ok(!GetOptions('topdir=s' => directory_option(\my $unused)), 'missing directory rejected');
    });
    like($text, qr/is not a directory/, 'message');
};

done_testing();
