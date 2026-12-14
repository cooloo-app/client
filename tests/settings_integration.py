"""Native self file API: two independent device caches for one test identity."""
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix='cooloo-settings-') as tmp:
    base = Path(tmp)
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]
    config = base/'test'
    env = dict(os.environ, COOLOO_CONFIG=str(config), COOLOO_HOST=f'127.0.0.1:{port}', SDL_VIDEODRIVER='dummy')
    def cli(*args):
        return subprocess.check_output([str(root/'cooloo-cli'), *args], env=env, text=True, timeout=15).strip()
    def wait(check):
        end = time.monotonic()+25
        while not check():
            if gui.poll() is not None or time.monotonic()>end:
                raise AssertionError((check, (base/'gui.log').read_text()[-1500:]))
            time.sleep(.1)
    def start():
        return subprocess.Popen([str(root/'cooloo-linux'), '--gui'], env=env, stdout=output, stderr=output)
    with (base/'server.log').open('w') as log, (base/'gui.log').open('w') as output:
        server = subprocess.Popen([str(root.parent/'server/coolood'), '-b', '127.0.0.1', '-p', str(port)], env=dict(env, COOLOO_HOME=str(base/'server')), stdout=log, stderr=log)
        gui = None
        try:
            for _ in range(100):
                try:
                    with socket.create_connection(('127.0.0.1', port), .1): break
                except OSError: time.sleep(.02)
            identity = cli('keygen')
            cli('-y', 'whoami', '--register', 'settings-test')
            cli('send', identity, 'settings sync probe')
            cache = config/'cache'
            gui = start()
            wait(lambda: any(cache.glob('*/*/rooms/*/messages.chat')))
            room = next(cache.glob('*/*/rooms/*/messages.chat')).parent
            owner = room.parent.parent
            shared = "settings.chat.custom_time=function() return 'SYNCED' end\n" + '--' + 'x'*5000
            override = "settings.chat.timezone='custom'\n"
            (owner/'settings.lua').write_text(shared)
            (room/'settings.lua').write_text(override)
            for folder in (room,owner):
                (folder/'settings.local.lua').write_text("settings.chat.timezone='utc'")
                wait(lambda: (folder/'.cooloo-sync/settings.lua').is_file())
            gui.terminate(); gui.wait(timeout=5)
            cache.rename(base/'device-one')
            gui = start()
            wait(lambda: (room/'settings.lua').is_file() and (owner/'settings.lua').is_file())
            assert (owner/'settings.lua').read_text()==shared and (room/'settings.lua').read_text()==override
            assert not list(cache.rglob('settings.local.lua'))
            wait(lambda: (room/'messages.chat').is_file() and 'SYNCED' in (room/'messages.chat').read_text())
            (owner/'settings.lua').write_text('settings.chat.timezone="utc"')
            wait(lambda: (owner/'.cooloo-sync/settings.lua').read_bytes().startswith(b'2 0\n'))
            (room/'settings.lua').unlink()
            wait(lambda: (room/'.cooloo-sync/settings.lua').read_bytes().endswith(b' 1\n'))
            gui.terminate(); gui.wait(timeout=5)
            cache.rename(base/'device-two'); (base/'device-one').rename(cache)
            (owner/'settings.lua').write_text('-- offline edit')
            gui = start()
            wait(lambda: not (room/'settings.lua').exists())
            wait(lambda: (owner/'.cooloo-conflicts/settings.lua.remote.2').is_file())
            assert (owner/'settings.lua').read_text()=='-- offline edit'
            assert (owner/'.cooloo-conflicts/settings.lua.remote.2').read_text()=='settings.chat.timezone="utc"'
            assert (room/'settings.local.lua').is_file()
            print('Settings integration: independent caches, identity + room, local exclusion, auto activation and deletion OK')
        finally:
            if gui and gui.poll() is None: gui.terminate(); gui.wait(timeout=5)
            server.terminate(); server.wait(timeout=5)
