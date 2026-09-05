#!/usr/bin/env python3
"""Experimental local FSKit mount. Requires the carrier-capable signed app installed.

Usage: python3 Scripts/try-local-volume.py mtp-DEVICE-ID '/Volumes/Mac MTP - Phone'
Unmount the existing MTP volume first. Press Return to unmount and detach.
The mount directory must already exist and belong to the current user.
"""
import os
import pathlib
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile


def run(*args):
    return subprocess.check_output(args)


def main():
    if len(sys.argv) != 3 or not re.fullmatch(r'mtp-[0-9a-f]{16,64}', sys.argv[1]):
        sys.exit(__doc__)
    selector, mountpoint = sys.argv[1:]
    path = pathlib.Path(mountpoint)
    if path.parent != pathlib.Path('/Volumes') or path.is_symlink() or not path.is_dir():
        sys.exit('Use an existing non-symlink mount directory directly under /Volumes.')
    if os.path.ismount(path):
        sys.exit('Unmount the current volume first.')
    directory = tempfile.mkdtemp(prefix='macmtp-carrier-')
    print('Carrier directory (retained if cleanup fails):', directory)
    try:
        image = pathlib.Path(directory) / 'carrier.img'
        with image.open('wb') as stream:
            stream.write(('MACMTP-CARRIER-V1\n' + selector).encode())
            stream.truncate(1024 * 1024)
        attached = plistlib.loads(run('/usr/bin/hdiutil', 'attach', '-nomount', '-readonly',
                                     '-imagekey', 'diskimage-class=CRawDiskImage', '-plist', str(image)))
        devices = [e['dev-entry'] for e in attached['system-entities'] if 'dev-entry' in e]
        device = next(d for d in devices if re.fullmatch(r'/dev/disk[0-9]+', d))
        try:
            run('/sbin/mount', '-F', '-t', 'macmtp', '-o', 'rdonly', device, str(path))
            print(run('/sbin/mount').decode())
            input('Check Finder Locations, then press Return to unmount and detach: ')
        finally:
            # Never force an unmount or remove a carrier still used by a mounted volume.
            if os.path.ismount(path):
                run('/sbin/umount', str(path))
            run('/usr/bin/hdiutil', 'detach', device)
            shutil.rmtree(directory)
    except BaseException:
        print('If the carrier remains attached, detach it before removing:', directory)
        raise


if __name__ == '__main__':
    main()
