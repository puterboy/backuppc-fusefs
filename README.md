# backuppc-fusefs

Mount [BackupPC](https://github.com/backuppc/backuppc) backups as a read-only filesystem.

`backuppc-fusefs.pl` makes all backups of a BackupPC server available as ordinary directories, so
that they can be searched, compared and restored with standard tools such as `ls`, `find`, `du`,
`diff`, `cp`, `tar` and `rsync`. Files are presented uncompressed, with their original names,
ownership, permissions, modification times, symlinks, extended attributes and ACLs. Every backup
appears as a complete directory tree, including incremental backups.

**This is a new program, not a new version of `backuppcfs.pl`.** It is inspired by that program, but
has its own directory layout, features and defaults, and is not a drop-in replacement. Scripts that
use paths below the mount point of `backuppcfs.pl` have to be adapted; see
[Coming from backuppcfs.pl](#coming-from-backuppcfspl).

**Status:** beta. Please report problems through the issue tracker. The program never modifies
the backups. If the user who runs it has write access, the BackupPC libraries can create or update
empty files named `LOCK`; see the section LIMITATIONS of the manual.

## Features

- **File history:** `/versions` lists all versions of each file, including files that have since
  been deleted.
- **Metadata history:** `/versions-metadata` lists every change of the owner, permissions, ACLs
  and other extended attributes of each file and directory.
- **Flexible restores with `rsync`:** select exactly what to restore, preview the changes, exclude
  files and keep the files that are replaced, directly from the command line.
- **Access by number or start time:** `/all` lists the backups of each host by number, and
  `/all-by-time` by start time.
- **Direct access to the latest and oldest completed backup** of every host through `/latest` and
  `/oldest`.
- **Fast directory traversal** with `find` and `du`.
- **Automatic updates:** new hosts and backups appear within seconds, without remounting.
- **Checksums without reading the files:** `user.backuppc.md5` contains the MD5 checksum of each
  file, for example to compare a system with its backup.
- **Access to a copy of the BackupPC data** or the data of another server.
- **A single Perl script** without configuration files.

## Mount layout

```
MOUNTPOINT
|-- all                                      all backups by number
|   `-- HOST
|       |-- 0                                oldest backup, with all of its files
|       |   |-- etc
|       |   |-- home
|       |   `-- ...
|       |-- ...
|       |-- 2467
|       |-- 2468                             latest backup, with all of its files
|       |-- oldest -> 0
|       `-- latest -> 2468
|-- all-by-time                              all backups by start time
|   `-- HOST
|       |-- 2021-01-03T10:11:14 -> ../../all/HOST/0
|       |-- ...
|       |-- 2026-12-28T12:00:00 -> ../../all/HOST/2467
|       |-- 2026-12-29T12:00:00 -> ../../all/HOST/2468
|       |-- oldest -> 2021-01-03T10:11:14
|       `-- latest -> 2026-12-29T12:00:00
|-- latest                                   latest completed backup of each host
|   `-- HOST -> ../all/HOST/2468
|-- oldest                                   oldest completed backup of each host
|   `-- HOST -> ../all/HOST/0
|-- versions                                 distinct versions of each file
|   `-- HOST
|       `-- etc
|           `-- fstab
|               |-- 2021-01-03T10:11:14 -> ../../../../all/HOST/0/etc/fstab
|               |-- 2021-04-20T11:00:01 -> ../../../../all/HOST/112/etc/fstab
|               `-- 2025-05-27T16:48:39 -> ../../../../all/HOST/1817/etc/fstab
`-- versions-metadata                        changes of permissions etc. of each file
    `-- HOST
        `-- etc
            `-- fstab
                |-- 2021-01-03T10:11:14 -> ../../../../all/HOST/0/etc/fstab
                `-- 2024-08-15T12:00:03 -> ../../../../all/HOST/1530/etc/fstab
```

Only `/all` contains the backups themselves. All other directories provide access to them through
symlinks:

| To access | Use |
|---|---|
| a backup by its number | `all/HOST/2467/etc/fstab` |
| a backup by its date | `all-by-time/HOST/2026-12-28T12:00:00/etc/fstab` |
| the latest completed backup | `latest/HOST/etc/fstab` |
| the oldest completed backup | `oldest/HOST/etc/fstab` |
| the versions of a file | `versions/HOST/etc/fstab/` |
| the changes of its permissions | `versions-metadata/HOST/etc/fstab/` |

## Requirements

- BackupPC 4 and its Perl libraries. Backups created by BackupPC 3 are supported. Tested with
  the development version of BackupPC 4.4.1 (December 2026), BackupPC::XS 0.63, Perl 5.26 and
  Fuse 0.16.1 on Ubuntu 18.04.
- FUSE 2 and the Perl module `Fuse`: package `libfuse-perl` on Debian and Ubuntu, `perl-Fuse` on
  Fedora, which also requires `perl-Sys-Syslog`.
- A 64-bit version of Perl.
- Read access to the BackupPC configuration and data, for example as user `backuppc` or as a
  member of its group.

## Installation

```
sudo install -m 755 backuppc-fusefs.pl /usr/local/bin/
```

## Usage

```
backuppc-fusefs.pl /mnt/backups                          # mount
ls /mnt/backups/latest/myhost/etc                        # browse the latest backup
ls /mnt/backups/all-by-time/myhost                       # list the backups by start time
ls -l /mnt/backups/versions/myhost/etc/fstab             # list all versions of a file
ls -lL /mnt/backups/versions-metadata/myhost/etc/fstab   # list all changes of its permissions
grep -l word /mnt/backups/versions/myhost/etc/fstab/*    # find the versions that contain a word
cp -a /mnt/backups/latest/myhost/home/user/project /tmp  # restore a directory
fusermount -u /mnt/backups                               # unmount
```

Preview a restore with `rsync`, and carry it out by omitting the option `-n`:

```
rsync -aHAXn --itemize-changes --exclude='*.log' --backup --suffix=.before-restore \
    /mnt/backups/latest/myhost/home/user/project/ /home/user/project/
```

Restore files while no backup of the host is in progress. Otherwise, files that BackupPC is
changing can result in the error "Device or resource busy". The section RESTORING FILES of the
manual contains further examples.

Further options:

```
backuppc-fusefs.pl --hosts 'web*,mail' /mnt/backups      # include only some hosts
backuppc-fusefs.pl --topdir /media/disk/backuppc --config-dir /media/disk/etc /mnt/backups
getfattr -n user.backuppc.md5 /mnt/backups/latest/myhost/etc/fstab
```

Mount the backups when the system starts, by means of an entry in `/etc/fstab`:

```
/usr/local/bin/backuppc-fusefs.pl /mnt/backups fuse allow_other,nofail 0 0
```

The program is then run by root, and executes the Perl code in the BackupPC configuration and in the
lists of backups, which user `backuppc` can normally modify. To avoid this, run it as a
[service](#service) instead.

By default, only the user who mounts the filesystem can access it. This excludes root. To give
access to others:

| Access | Options |
|---|---|
| Current user | (none) |
| Current user and root | `-o allow_root` |
| Current user, root and group `backuppc` | `-G backuppc -m 750 -o allow_other` |
| All users | `-o allow_other` |

File permissions still apply. Unless the program is run by root, `allow_root` and `allow_other`
require `user_allow_other` in `/etc/fuse.conf`.

`backuppc-fusefs.pl --help` summarizes the options, and `backuppc-fusefs.pl --man` displays the
complete manual.

## Service

On systems with systemd, the program can also be run as a service instead of using `/etc/fstab`. The
service mounts the backups when the system starts, and mounts them again if the program fails. It is
run by user `backuppc`, and requires `user_allow_other` in `/etc/fuse.conf`:

```
sudo install -m 644 systemd/backuppc-fusefs.service /etc/systemd/system/
sudo install -d -o backuppc -g backuppc -m 750 /mnt/backups
sudo systemctl daemon-reload
sudo systemctl enable --now backuppc-fusefs
```

Root and the members of group `backuppc` have access. To change the mount point or the options, run
`sudo systemctl edit backuppc-fusefs`, enter the new settings, and restart the service:

```
[Service]
Environment="MOUNTPOINT=/srv/backups"
Environment="OPTIONS=-G backuppc -m 750 -o allow_other --exclude-hosts test"
```

The new options replace the default ones. Without `-G backuppc -m 750`, all users have access. A new
mount point has to exist and belong to user `backuppc`; create it with `install -d` as above.

Display the state and the messages of the service, or remove it:

```
systemctl status backuppc-fusefs
journalctl -u backuppc-fusefs
sudo systemctl disable --now backuppc-fusefs
sudo rm /etc/systemd/system/backuppc-fusefs.service
```

## Coming from backuppcfs.pl

All paths below the mount point differ:

| backuppcfs.pl | backuppc-fusefs.pl |
|---|---|
| `HOST/2468` | `all/HOST/2468` |
| `HOST/2026-12-29 12:00:00` | `all-by-time/HOST/2026-12-29T12:00:00` |
| `HOST/latest` | `latest/HOST` or `all/HOST/latest` |
| `HOST/oldest` | `oldest/HOST` or `all/HOST/oldest` |

`latest` and `oldest` refer to completed backups only, and not to partial backups or backups in
progress.

The options of `backuppcfs.pl` are accepted, but some of them behave differently. In particular,
`--mode` is always octal: `-m 750` and `-m 0750` are equivalent.

Elapsed time in seconds for a directory tree of about 161,000 files and directories in a full
backup, unless stated otherwise (version 0.9.5, median of three runs, new mount for each run):

| Operation | backuppcfs.pl | backuppc-fusefs.pl |
|---|---:|---:|
| `find -name` | 13.3 | 3.6 |
| `find -printf %s`, first run | 13.5 | 7.1 |
| `find -printf %s`, second run | 13.0 | 4.1 |
| `find -printf %s`, incremental backup | 14.1 | 7.4 |
| `du` | 13.0 | 6.8 |

New hosts and backups appear within seconds, without remounting. In `backuppcfs.pl`, they can take
up to 22 and 11 hours, respectively.

Hardlinks are preserved, except in backups created by BackupPC 3, where hardlinked files appear as
separate files with the same contents.

The comments at the top of the script describe the differences in detail.

## Tests

```
prove tests/
```

The tests generate their own sample backups, and do not access existing backups. They require the
BackupPC libraries. The tests in `mount.t` mount the sample backups, and are skipped if FUSE is not
available. Those in `service.t` run the service with a temporary mount point, and are skipped if
FUSE or the systemd instance of the current user is not available.

## Credits

This is a brand new implementation, but the idea and many of the core features come from the
developers of the original `backuppc-fuse.pl` and its successor `backuppcfs.pl`: Stephen Day, Pieter
Wuille, Craig Barratt, Orion Poplawski and Paul Fox. Craig Barratt is also the author of BackupPC.

Other contributors:

- Andreas Schnederle-Wagner (2026): review and fixes

## License

Copyright (C) 2026 Jeffrey J. Kosowsky

GNU General Public License, version 3 or later. See [LICENSE](LICENSE).
