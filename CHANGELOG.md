# Changelog

## 0.9.7 (2027-01-01)

This version contains the results of several independent reviews of the whole program.

Incomplete, incorrect or outdated data while BackupPC deletes a backup:

- If a backup is merged into the preceding one, directories that are merged slowly, and shares that
  have not been added to the list yet, result in the error "Device or resource busy". Previously,
  files and shares could be missing without an error, even after the deletion.
- The same error results for directories of a BackupPC 3 backup that is being deleted, and of
  incremental backups that are based on it, for directories of the first BackupPC 4 backup of a
  host, and for parts of a full backup that are deleted with `BackupPC_backupDelete -s`.
  Previously, they appeared to be incomplete or empty.
- Shares and directories that are deleted from a BackupPC 4 backup with `BackupPC_backupDelete -s`
  disappear within seconds, except for information that the kernel retains for up to 5 minutes.
  Previously, they could be displayed until the next backup.
- The names in a private directory are no longer listed in `/versions` for users without access to
  it while BackupPC changes its parent directory.

Damaged or missing data:

- The attributes of BackupPC 3 backups that were converted with `BackupPC_migrateV3toV4` are
  verified. Previously, damage could result in missing files or terminate the program.
- Damaged attributes of other BackupPC 3 backups result in an I/O error if the BackupPC libraries
  detect the damage, or if they are missing from the file. This also applies to hardlinks to files
  in the affected directory. Previously, files were displayed with other owners and permissions.
- Hardlinked files whose attributes are damaged or missing result in an I/O error. Previously,
  previous contents could be displayed.
- A backup that is based on a full backup that does not exist, or is not in the list of backups,
  results in an I/O error. Previously, it appeared to be incomplete.
- A host results in an I/O error if its list of backups is missing although backups exist, or if
  the data directory is missing, for example because it is not mounted. Previously, the host
  appeared to have no backups.
- Damaged lists of files in the format of the test versions of BackupPC 4 are detected.
- Symlinks with a target of more than 64 KiB result in an I/O error instead of a shortened target.

Signals:

- The program consists of two processes: one serves the filesystem, and the other one unmounts it
  when the program is terminated. Previously, repeated signals could crash or block the program.
- A program that is waiting for open files to be closed no longer removes a later mount at the same
  mount point when it receives another signal.
- The filesystem is also unmounted if the server process crashes, and after SIGQUIT (`Ctrl-\`).
- Terminating the command while it is starting in the background prevents the mount.
- The service is stopped within 10 seconds if another process uses the filesystem.

Other changes:

- If BackupPC replaces a backup under the same number, files have their new contents even if their
  size and modification time are unchanged.
- Directories of a backup in progress are also updated if the clock has been set back.
- With `--correct-links`, the target of a symlink cannot be outside of the backup if it contains
  the name `..`.
- The mount options `umask`, `uid` and `gid` are ignored, because they replaced the stored
  permissions and owners of all files.
- On Debian, `config.pl` is read from the directory specified with `--config-dir`. Previously, only
  the list of hosts was read from there.
- The exit status is 2 if `allow_root` and `allow_other` are combined.
- Control characters in messages are replaced.
- Documented further limitations, including those of interrupted backups and of hardlinks in
  BackupPC 3 backups.

## 0.9.6 (2026-12-31)

The first two changes are based on a review and a pull request by Andreas Schnederle-Wagner:

- A backup that BackupPC has just removed is no longer displayed with the contents of the next one
  if the list of backups was written in the same second.
- While BackupPC changes the backups, a file that has been replaced by a directory in a later backup
  no longer appears to be a directory with other contents or without contents. Accessing it results
  in the error "Device or resource busy".
- Documented which information can be outdated during and shortly after a backup.

## 0.9.5 (2026-12-31)

The following changes are based on a review and a pull request by Andreas Schnederle-Wagner:

- While BackupPC changes a directory of a completed backup, accessing it results in the error
  "Device or resource busy". This occurs during an incremental backup, and while a backup is
  deleted. Previously, new, changed or missing files could be displayed without an error.
- `/latest` does not refer to the copy of a backup that BackupPC makes before it starts the next
  one.
- A backup whose directory is missing, although it is in the list of backups, results in an I/O
  error. The same applies to earlier backups that depend on it. Previously, they could be displayed
  with the contents of a later backup.
- Reading a file whose damaged contents are longer than its recorded size results in an I/O error.
  Previously, such damage was often not detected.
- Files can be opened reliably while many processes read a backup that has just changed. Previously,
  the error "Stale file handle" could occur.
- Modification times after January 2038 are displayed correctly.
- If SELinux is active, stored SELinux labels are not listed. Previously, `rsync -X` and `cp -a`
  assigned the label of the mounted filesystem to restored files.
- Hardlinks in BackupPC 3 backups whose target starts with `./` are accessible.
- The mask of an ACL is no longer missing if a file has the setgid bit and neither the owner nor the
  group has permissions.
- An attribute named `user.backuppc.md5` that is stored in the backup takes precedence over the
  checksum.
- Changes of the list of backups within the same second are detected, and a list that BackupPC has
  not replaced completely results in an I/O error instead of a host without backups.
- The messages of the BackupPC libraries are logged instead of being retained in memory.
- The program ignores the setting `MyPath` of BackupPC, which could prevent it from finding
  `fusermount`.

Other changes:

- Documented how to restore files while BackupPC is running, and which version of `rsync` is
  required to exclude SELinux labels.
- Documented that this is a new program and not a drop-in replacement for `backuppcfs.pl`, and how
  the paths correspond.

## 0.9.4 (2026-12-31)

- Renamed `/versions-attributes` to `/versions-metadata`, as opposed to `/versions`, which lists the
  changes of the contents.
- The symlinks named after the start time of a backup are now in `/all-by-time/HOST` instead of
  `/all/HOST`, which contains the numbered backups. Both directories have the symlinks `latest` and
  `oldest`.
- Added the mount option `nofail`, and documented how to mount the backups with `/etc/fstab`.
- Added an optional systemd service, `systemd/backuppc-fusefs.service`.
- The filesystem is also unmounted on systems without `fusermount` when the program is terminated.
  `fusermount3` or `umount` is used instead.
- The IDs of users and groups in the ACLs of tar backups are looked up only once, because a slow
  directory service could delay every access to the filesystem.
- A damaged list of backups results in an I/O error instead of a host without backups, and the
  damaged contents of a symlink or device file in an I/O error instead of a wrong or empty target.
- A directory no longer appears to be empty if BackupPC replaces its list of files while it is read,
  or if an interrupted backup has left a temporary file. If a new backup starts while the top
  directory of the latest backup is read, the directory is read again instead of returning an error.
- The filesystem is always mounted with `nosuid` and `nodev`. Previously, setuid programs and device
  files in the backups could take effect if the backups were mounted with `/etc/fstab`, because
  `mount` requests the opposite by default.
- `/versions` lists the changes of device files, whose size is recorded as zero.
- The program ignores the signal `SIGPIPE`. Previously, it was terminated and left an unusable mount
  point, for example if its output was piped to a program that had ended.
- With `--foreground`, an invalid mount option results in a non-zero exit status.
- `user.backuppc.md5` is not available for a hardlinked file whose attributes are missing.
  Previously, it contained the checksum of an empty file.
- An entry with an invalid ID in the ACL of a tar backup is left out.
- Error messages start with the name of the program, and invalid options result in exit status 2.
  Documented the exit status in the manual.
- Documented that the BackupPC libraries execute Perl code in the lists of backups, so that
  `--topdir` requires data from a trusted source.
- A stored ACL that is displayed as an ACL of the kernel can no longer be read under its original
  name, under which it is not listed either.

## 0.9.3 (2026-12-30)

Most of the following changes are based on a review and pull requests by Andreas
Schnederle-Wagner.

New:

- Added `/versions-attributes`, which lists every change of the owner, group, permissions, ACLs and
  other extended attributes of each file and directory.

Safety:

- The pool is never modified. Previously, if the program had write access to it, attributes of
  hardlinked files that were stored by an early version of BackupPC 4 could be converted and later
  be deleted by `BackupPC_nightly`.
- Damaged attributes no longer crash the program or result in wrong attributes. Their checksum is
  verified before they are used. This does not apply to BackupPC 3 backups, which have no checksum.
- The tests no longer access the BackupPC data of the system on Debian.

Errors instead of incomplete data:

- A copy of the latest backup that is made while a new backup starts is complete. Previously,
  directories could appear to be empty.
- Reading a file whose stored contents are damaged or incomplete results in an I/O error, including
  a wrong checksum at the end of compressed contents. Previously, the file could appear to be
  shorter, and was copied without an error.
- A file that is missing from the pool results in an I/O error instead of "No such file or
  directory", which `rsync` and `tar` ignore. This also applies to hardlinks without a target.
- A hardlinked file whose attributes are missing results in an I/O error instead of an empty file.
- A directory on disk that cannot be read results in an I/O error. Previously, it appeared to be
  empty, or in an incremental backup to have the contents of a later backup.
- An unreadable list of hosts results in an I/O error.
- The number of open files is limited, because directories would otherwise appear to be empty.
- Files that change during a backup are read up to their current size.

Permissions and ACLs:

- The top directory of a share has its stored owner, permissions and modification time.
- Directories in `/versions` are accessible only to users who have access to them in all backups.
- The mask of an ACL equals the group permissions of the file.
- A stored ACL that is displayed as an ACL of the kernel is not listed as an additional attribute.

Other changes:

- Incremental backups are read directly instead of by means of `BackupPC::View`, which reduces the
  processor time by about one third. The additional checks increase the processor time for full
  backups by about 15%.
- Searching the versions of all files in a large directory is much faster. Entries that are shared
  by several backups are counted only once in the cache, which previously overflowed: for 2,000
  files in 45 backups, the time decreases from several minutes to less than one second. The first
  listing of a directory in `/versions` requires about half of the time.
- Directories in a backup in progress are updated every 10 seconds.
- If several shares have the same location, such as `home` and `/home`, the files of all of them are
  displayed instead of those of one share.
- With `--correct-links`, targets such as `/../etc` are corrected.
- A change of the permissions of a list of backups is detected while the filesystem is mounted.
- Documented how to restore files with `rsync`, and added a troubleshooting section, additional
  limitations and the tested versions to the manual.
- Added tests with a real mount and with backups in the format of BackupPC 3.

## 0.9.2 (2026-12-30)

- Added `--topdir` and `--config-dir`, which give access to a copy of the BackupPC data or to the
  data of another server.
- Added `--hosts` and `--exclude-hosts`, which select the hosts to include.
- Added the extended attribute `user.backuppc.md5`, which contains the checksum of a file as stored
  by BackupPC. It is omitted from the list of attributes, so that it is not added to restored files.
- Fixed outdated file contents after BackupPC replaces a backup under the same number.
- A directory whose list of files cannot be read, and a file whose contents were not stored, result
  in an I/O error instead of appearing empty. A directory without a list that contains
  subdirectories on disk is reported in the log.
- A host whose list of backups cannot be read results in an error such as "Permission denied", and
  a message in the log, instead of appearing to have no backups.
- Empty `attrib` files of earlier versions of BackupPC are no longer renamed to `attrib_0`, which
  occurred if the program was run with write access to the backups.
- Default mount options such as `attr_timeout` can be disabled with the prefix `no_`.
- `allow_root` in combination with `allow_other` is rejected with a clear message.
- Backups of a host with the same local start time have distinct names.
- Repeated errors are logged again after 10 minutes.
- Hardlinked files have inode numbers based on a longer hash, and the process retains its umask.
- Documented how to search all versions of a file with `grep`.

## 0.9.1 (2026-12-30)

- The default filesystem name, as displayed by `mount` and `df`, is `backuppc-fusefs`.
- Added `--no-foreground` and `--no-correct-links`, which `backuppcfs.pl` also accepts.
- Added a warning if the mount options allow all users to read all files.
- A backup whose list of shares is missing results in an I/O error instead of appearing empty.
- Added tables of all options and their defaults to the manual, and documented `allow_root`.

## 0.9.0 (2026-12-29)

Initial release. A new program, inspired by `backuppcfs.pl`; see the
[README](README.md#coming-from-backuppcfspl) for the differences.
