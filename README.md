# CC-RAID

A networked RAID-0 file store for CC:Tweaked.

## Architecture

- `master.lua`: central metadata, client API, striping and lock manager.
- `node.lua`: storage agent. Run one agent on each computer which owns one or more disk drives.
- `client.lua`: client library for other CC:Tweaked computers.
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

This is a CC:Tweaked application-level file store, not a block device and not a native Windows/Linux mount. Clients access it through the Lua API in `client.lua`. The first version uses RAID-0 only.
