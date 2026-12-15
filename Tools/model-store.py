"""Produce an immutable download inventory, or migrate a verified local install."""
import hashlib, json, os, subprocess, sys
from pathlib import Path

root = Path(__file__).resolve().parent
def digest(p):
    h = hashlib.sha256()
    with p.open('rb') as f:
        for b in iter(lambda:f.read(1024**2), b''):
            h.update(b)
    return h.hexdigest()

def manifest(assets):
    records = []
    for group, model in json.loads((root/'speech-assets.json').read_text()).items():
        for name, size, expected in model['files']:
            path = group+'/'+name
            file = assets/path
            assert file.stat().st_size == size
            sha = digest(file)
            if len(expected)==40:
                assert hashlib.sha1(f'blob {size}\0'.encode()+file.read_bytes()).hexdigest()==expected
            else: assert sha==expected
            url = 'https://huggingface.co/{repo}/resolve/{revision}/'.format(**model)+name
            records.append(dict(path=path, size=size, sha=sha, url=url))
    for name, sha in json.loads((root/'visual-assets.json').read_text()).items():
        path = 'Dexter/weights/'+name
        file = assets/path
        assert digest(file)==sha
        url = 'https://huggingface.co/SteelmanLabs/Dexter-1-0.8B/resolve/145b45ae6225c1623f0da38c93705b7cb0a6a4c6/'+name
        records.append(dict(path=path, size=file.stat().st_size, sha=sha, url=url))
    return records

if __name__ == '__main__':
    mode,source=sys.argv[1:]
    src=Path(source)
    records=manifest(src)
    inventory=root.parent/'Resources/Models.json'
    if mode=='generate':
        inventory.write_text(json.dumps(records,indent=2)+'\n')
    elif mode=='migrate':
        assert records==json.loads(inventory.read_text())
        dest=Path.home()/'Library/Application Support/DesktopVoice/Models'/digest(inventory)[:16]
        for item in records:
            target=dest/item['path']
            target.parent.mkdir(parents=True,exist_ok=True,mode=0o700)
            if target.exists():
                assert digest(target)==item['sha']
                continue
            subprocess.run(['cp','-c',src/item['path'],target],check=True)
        print('Verified and migrated',len(records),'model files',dest)
    else: raise ValueError(mode)
