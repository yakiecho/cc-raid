# CC-RAID

A networked RAID-0 file store for CC:Tweaked.

## Architecture

- `master.lua`: central metadata, client API, striping and lock manager.
- `node.lua`: storage agent. Run one agent on each computer which owns one or more disk drives.
- `client.lua`: direct Rednet client API for other CC:Tweaked programs.
- `raidfs.lua`: remote filesystem driver and file-handle implementation.
- `unfs.lua`: installs hooks into the existing global `fs` table.
- `raid-shell.lua`: starts the normal CraftOS shell after installing the hooks.
- `setup.lua`: interactive configuration generator.

The master stores file metadata and distributes fixed-size chunks across registered storage nodes. Each node writes chunks to its locally mounted disk-drive media. This is intentional: a disk drive's mounted filesystem belongs to the computer hosting that drive, so a remote peripheral call alone does not give the master access to the remote mount path.

## Install

Copy the repository files to each participating computer. Configure `config.lua` on each computer:

- Master: `role = "master"`
- Storage computer: `role = "node"`, with one or more disk drives attached locally
- Client: `role = "client"`

Run `setup.lua` to generate a local config, then run `startup.lua` or the role script manually.

Each storage computer must have a modem and at least one disk drive with a data disk inserted. Give each disk a unique label if you want easier identification. Configure the storage node with the master computer ID. The master and node must use the same token when security is enabled.

A client example:

```lua
local RAID = dofile("client.lua").new({ master_id = 10 })
assert(RAID:write("notes/hello.txt", "Hello from CC:Tweaked"))
local contents = assert(RAID:read("notes/hello.txt"))
print(contents)
```

Replace `10` with the actual master computer ID. The API accepts string data and returns string data.

### Transparent filesystem access

Configure a CC:Tweaked computer as role `client`, set its master computer ID and the same security settings as the master, then reboot it. `startup.lua` loads `unfs.lua` before starting the normal CraftOS shell. The hook modifies the existing global `fs` table in place.

The default mountpoint is `/raid`. Set `filesystem.mountpoint` to change it. Set `filesystem.enabled = false` or `mode = "disabled"` to disable interception. `transparent` normalizes safe path segments and blocks traversal outside the mount. `strict` rejects all `.` and `..` segments in RAID paths.

Programs in the hooked environment use ordinary filesystem calls:

```lua
local h = fs.open("/raid/notes/hello.txt", "w")
h.write("Hello from a normal CC:Tweaked program")
h.close()

local h = fs.open("/raid/notes/hello.txt", "r")
print(h.readAll())
h.close()

for _, name in ipairs(fs.list("/raid/notes")) do print(name) end
```

The adapter routes paths under the configured mountpoint over Rednet. Other paths use the local filesystem. Programs do not need to import `client.lua`. This is a Lua-level hook, not a native mount or security boundary. It cannot intercept function references saved before installation, custom environments with another `fs` table, or code that replaces the API later. Load `unfs.lua` in each independent environment that needs the mount.

### Network API

Other CC:Tweaked computers can also call `client.lua` directly. The protocol is Rednet-based and supports read, write, delete, list, stat, exists, isDir, mkdir, move, copy and capacity operations.

## Security

Security is selected per installation in `config.lua`:

- `off`: no application authentication. Use only on a trusted network.
- `token`: require a shared access token.
- `allowlist`: require a shared token, an allowed client ID, and explicitly allowed storage node IDs on the master. On each node, set `master_id` to the master's computer ID.

Rednet does not encrypt traffic. A token is an access check, not transport encryption. Do not treat this as protection against an attacker who can monitor or inject network traffic.

## RAID-0 semantics

RAID-0 stripes file data across available storage nodes. It improves aggregate capacity and throughput, but has no redundancy. Losing one participating disk/node can make files incomplete or unavailable. Keep independent backups.

The implementation uses a configurable chunk size and records the node and chunk placement in the master metadata. A file write is staged as temporary chunks and published in metadata only after every chunk is written successfully. The metadata database lives on the master computer at `.ccraid/metadata.db`. Back it up together with the storage media. Without this file, the chunk placement map is lost.

## Locking

The master uses FIFO, cooperative exclusive locks per file. Conflicting operations wait for the lock to be released. They do not fail with a "busy" error. Reads and writes to the same file are serialized to keep the first implementation predictable. Lock waits are bounded only by the optional configured timeout (zero means wait indefinitely).

## Limitations

This is a CC:Tweaked application-level file store, not a block device and not a native Windows/Linux mount. The filesystem hook operates inside Lua environments. Direct Rednet access uses `client.lua`. The first version uses RAID-0 only.
