import hashlib

def index_members(archive):
    infos = {}
    names = set()
    for entry in archive.infolist():
        if entry.is_dir():
            continue
        if entry.filename in names:
            raise ValueError(f'duplicate ZIP entry: {entry.filename}')
        names.add(entry.filename)
        basename = entry.filename.rsplit('/', 1)[-1].casefold()
        infos.setdefault(basename, []).append(entry)
    return infos

def qualified_member(archive, infos, name, size, crc, sha1):
    named = infos.get(name.casefold(), ())
    for entry in named:
        if entry.file_size != size or entry.CRC != int(crc, 16):
            continue
        data = archive.read(entry)
        if hashlib.sha1(data).hexdigest() == sha1:
            return data
    raise ValueError(f"{name}: required {size} bytes, CRC32 {crc}, SHA-1 {sha1}; no valid matching entry")

