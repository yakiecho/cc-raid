# CC-RAID

A networked RAID-0 file store for CC:Tweaked.

## Architecture

- `master.lua`: central metadata, client API, striping and lock manager.
- `node.lua`: storage agent. Run one agent on each computer which owns one or more disk drives.
- `client.lua`: direct Rednet client API for other CC:Tweaked programs.
- `raidfs.lua`: remote filesystem driver and file-handle implementation.
- `unfs.lua`: installs hooks into the existing global `fs` table.
- `ccraid-client-service.lua`: optional background entrypoint for Radiance service managers.
- `lib/path.lua`: resolves package files independently of the current working directory.
- `lib/storage.lua`: validates node reports and aggregates RAID capacity and availability.
- `raid-shell.lua`: legacy compatibility entrypoint; installs the driver without managing a shell.
- `setup.lua`: interactive configuration generator.
- `install.lua`: transactional installer and updater with GitHub/jsDelivr sources and optional Radiance service registration.
- `radiance/ccraid-client.service`: Radiance Service Manager unit for the Client filesystem service.
- `admin.lua`: authenticated administration CLI for nodes, clients, access lists and metadata backups.
- `docs/NETWORK-SECURITY-ADMINISTRATION.md`: full network topology, installation, security and admin command guide.

The master stores file metadata and distributes fixed-size chunks across registered storage nodes. Each node writes chunks to its locally mounted disk-drive media. This is intentional: a disk drive's mounted filesystem belongs to the computer hosting that drive, so a remote peripheral call alone does not give the master access to the remote mount path.

## Network and administration guide

The full [network topology, physical wiring, security setup and administration manual](docs/NETWORK-SECURITY-ADMINISTRATION.md) documents the Master/Storage Node/Client layout, wireless and wired modem options, allowlists, startup order, troubleshooting and every admin command.

All participants communicate through Rednet and the Master. Each computer needs its own opened modem. Do not mount Storage Node disks directly from a Client or send storage commands to a node outside the Master RPC path.

For an authenticated admin Client, add its computer ID to `security.admin_ids` on the Master. In `allowlist` mode it must also be in `security.allowed_ids`. Then run these commands on that Client:

```sh
cd /usr/lib/ccraid
admin.lua status
admin.lua nodes
admin.lua clients
admin.lua access
admin.lua node <storage-node-id>
admin.lua backup
```

Access management commands are available in `allowlist` mode: `allow-client`, `deny-client`, `allow-node`, `deny-node`, `grant-admin` and `revoke-admin`. See the full guide for their effect and safety restrictions.

## Install

Run the installer on every Master, Storage Node, and Client computer:

```sh
wget https://cdn.jsdelivr.net/gh/yakiecho/cc-raid@main/install.lua install.lua
install.lua
```

The default source is jsDelivr. To use GitHub raw downloads instead, start the installer with `--github`:

```sh
install.lua --github
```

The installer reads the current GitHub commit and recursive file tree, then downloads all selected files from that exact commit. This prevents a single installation from mixing files from different revisions. It stages the package in `/usr/lib/ccraid.installing` and replaces `/usr/lib/ccraid` only after all downloads pass their size checks. Existing `config.lua` values are preserved; new defaults are added from `config.example.lua`. The installer does not overwrite the computer's root `startup.lua`. If a Radiance Client service already exists, the installer stops it before replacing the package and offers to start it again afterward without changing its enable state.

On a fresh installation, the installer offers to run the interactive setup. Select the computer role:

- Master: `role = "master"`
- Storage computer: `role = "node"`, with one or more disk drives attached locally
- Client: `role = "client"`

For an existing installation, rerun the installer to update the package. It preserves the current configuration and does not run setup again. Run `/usr/lib/ccraid/setup.lua` manually only when you intend to replace the current configuration.

For a standalone CraftOS installation, run `/usr/lib/ccraid/startup.lua` from the computer's existing startup sequence. On a Client it installs the filesystem driver and returns, allowing CraftOS to start the normal shell. On a Master or Storage Node it starts that role's service loop. CC-RAID does not create a prompt or replace the shell.

### Radiance integration

When the installer detects the Radiance Service Manager, it installs `ccraid-client.service` into `/etc/radiance/services`. It does not modify Radiance core files.

Configure this computer with `role = "client"` using `/usr/lib/ccraid/setup.lua`. Then enable the service:

```sh
systemctl daemon-reload
systemctl enable ccraid-client
systemctl status ccraid-client
```

Enabling the service starts it immediately and makes it start with Radiance. It runs `/usr/lib/ccraid/ccraid-client-service.lua` in a managed Multishell tab and installs the filesystem hooks in the shared CraftOS runtime. Stopping the service restores the original `fs` methods:

```sh
systemctl stop ccraid-client
systemctl start ccraid-client
systemctl disable ccraid-client
```

Do not also load `/usr/lib/ccraid/startup.lua` as a standalone Client startup entry on the same Radiance computer. The managed service owns the Client filesystem hook.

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

The default mountpoint is `/raid`. Set `filesystem.mountpoint` to change it. Set `filesystem.enabled = false` or `mode = "disabled"` to disable interception. In `transparent` mode, `fs.combine` follows native path normalization, so `cd ..` from the RAID root moves to its parent. Raw filesystem paths which cross the mount boundary are still rejected. `strict` rejects all `.` and `..` segments in RAID paths.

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

The adapter routes paths under the configured mountpoint over Rednet. Other paths use the local filesystem. Programs do not need to import `client.lua`.

The adapter implements the CC:Tweaked filesystem operations `open`, `list`, `exists`, `isDir`, `combine`, `getSize`, `getFreeSpace`, `getCapacity`, `getDrive`, `isReadOnly`, `isDriveRoot`, `attributes`, `find`, `complete`, `makeDir`, `delete`, `move` and `copy`. File handles support read, readLine, readAll, write, writeLine, flush, close and seek. Open modes `r`, `w`, `a`, `r+`, `w+` and their binary variants are supported. Copy and move also work between local storage and RAID.

`fs.combine` recognizes the mount path as a root alias. For example, `edit raid/a.lua` resolves to `/raid/a.lua` even when the current directory is elsewhere. The mountpoint and its parent directories are visible through `fs.list`, `fs.exists`, `fs.isDir` and `fs.attributes`, just like a mounted filesystem. `fs.find` traverses local and RAID paths and returns an empty result for missing paths. `fs.complete` follows CraftOS completion rules, including hidden-file and directory suggestions. Missing paths also follow native query semantics: `fs.getDrive` returns no value and `fs.isDriveRoot` returns `false`.

This is a Lua-level hook, not a native mount or security boundary. It cannot intercept individual function references saved before installation, or isolated environments which use a different `fs` table. Load `unfs.lua` in each independent environment that needs the mount. The current file-handle implementation buffers a complete file in client memory and sends complete file contents over Rednet, so very large files remain constrained by available RAM and Rednet packet size.

**Radiance UnBIOS:** update `boot/radbios/unbios.lua` from the companion `cc-radiance` repository. It installs the mount-aware `fs.combine` wrapper before the replacement BIOS copies the native filesystem API. Network-backed file operations are installed later by `unfs.lua`, once the Rednet API is available. The early wrapper reads `filesystem.mountpoint` and `filesystem.mode` from `/usr/lib/ccraid/config.lua`.

Run the compatibility smoke test on a client with the master and storage nodes online:

```sh
lua /usr/lib/ccraid/tests/fs-compat.lua
lua /usr/lib/ccraid/tests/client-events.lua
lua /usr/lib/ccraid/tests/storage.lua
```

The test exercises the mount listing, `open` modes, text and binary writes, `seek`, `attributes`, `find`, `complete`, nested `copy` and `move`, missing-path queries, and copies between local storage and RAID. It creates and removes temporary test files.

The storage test first checks availability aggregation with online, stale and incomplete node reports. It then verifies that every mounted data disk passed its hidden marker write/read check, writes up to 512 KiB of temporary test data while keeping at least 256 KiB free, verifies read-back and occupancy growth, checks that all registered nodes remain available, and removes the temporary directory. Run it on a client with all storage nodes online. It does not intentionally fill disks to 100%.

### Error handling on standard CraftOS

The RAID filesystem adapter contains remote transport failures. If the Master does not answer, the filesystem calls return safe fallback values and the adapter does not print connection errors to the terminal. The local filesystem remains available. A missing RAID path may look like an empty or unavailable path while the client is offline.

An authentication rejection is sent as an explicit `auth_rejected` reply. Replies with an invalid authenticator are ignored while the client waits for a valid reply or timeout. This prevents a forged or modified response from generating a misleading authentication error. This behavior requires the updated Master and Client protocol implementation, so update both sides together. A valid error reply from a reachable Master can still be returned to the calling program. A failed operation does not imply that the remote file was changed.

### Offline client behavior

The client sends one startup probe to the Master. If no reply arrives within the configured startup connection window, the client stays offline for the rest of that Lua runtime. It does not retry, poll or reconnect automatically, even after the modem or network becomes available. The filesystem hook remains a passive driver and returns safe fallback values without writing errors to the terminal. Restart the computer or client runtime to perform a new startup probe.

If the client was online and a later request times out, it also switches to the offline state. No subsequent filesystem call sends another packet during that runtime.

The client preserves unrelated CraftOS events while waiting for a Rednet reply. Keyboard, paste, mouse and terminal events are returned to the event queue after the network request completes, rather than being consumed by the receive loop.

`startup_delay` (default 3 seconds) sets the minimum response window for the single startup handshake. It is not a pre-start sleep: Rednet initializes immediately and the client waits for the Master reply during the handshake. `connect_timeout` (default 2.5 seconds) can increase that window; the larger value is used. Set `startup_delay` to `0` to rely on `connect_timeout` alone. Unrelated CraftOS and Radiance events are preserved while waiting. Filesystem metadata queries use `query_timeout` (default 2.5 seconds). File reads and mutations use `request_timeout`.

### Storage capacity and occupancy

Update the Master and every storage node to the same current CC-RAID version. The updated Master treats a missing `verified_disks` report from an older node as incomplete, so mixed versions intentionally do not report the whole array as available.

At startup and whenever a disk is first seen, each storage node creates a hidden `.ccraid/.mount-check` marker on every mounted data disk, then reads it back. The marker contains the node and disk identity; it is private CC-RAID metadata and does not alter user files. Each health report rewrites and reads the marker again, which also detects disks that have become read-only. Node reports include both the mounted disk count and the number whose marker, capacity and free-space checks passed. The Master aggregates these cached values, so a client storage query does not start a slow status request to every node. A report expires after 15 seconds without an announcement. If any registered node is offline or any mounted disk fails verification, `complete` and `available` are false. Partial capacity totals are still returned for diagnosis, with `verified_disks` and `unverified_disks` showing the disk-level result.

The direct client API returns capacity, occupied space, free space and the occupancy percentage:

```lua
local Client = dofile("/usr/lib/ccraid/client.lua")
local raid = Client.new()
local stats, err = raid:storage()

if stats and stats.available then
  print("Capacity: " .. stats.capacity .. " bytes")
  print("Used: " .. stats.used .. " bytes")
  print("Free: " .. stats.free .. " bytes")
  print("Usage: " .. string.format("%.1f%%", stats.used_percent))
end
```

The same information is available from the filesystem hook manager without adding custom methods to CraftOS's global `fs` API:

```lua
local RAID = dofile("/usr/lib/ccraid/unfs.lua")
local stats, err = RAID.storage()
```

The standard filesystem calls `fs.getCapacity("/raid")` and `fs.getFreeSpace("/raid")` continue to return total capacity and free bytes. `client:capacity()` also keeps its original first two return values and now additionally returns used bytes, occupancy percentage and the complete statistics table. It returns `nil, error` when the aggregate is incomplete, so legacy callers cannot mistake partial totals for the full array. All byte counts refer to the underlying mounted data disks, including any non-RAID files stored on those disks.

### Network API

Other CC:Tweaked computers can also call `client.lua` directly. The protocol is Rednet-based and supports read, write, delete, list, stat, exists, isDir, mkdir, move, copy and capacity operations.

## Security

Security is selected per installation in `config.lua`:

- `off`: no application authentication. Use only on a trusted network.
- `token`: require a shared secret and a per-packet keyed BLAKE3 authenticator.
- `allowlist`: require the same packet authenticator plus an allowed client ID, and explicitly allowed storage node IDs on the master. On each node, set `master_id` to the master's computer ID.
- `admin_ids`: separate list of Client computer IDs allowed to call the administration API. In `allowlist` mode an administrator must also be listed in `allowed_ids`.

The shared secret must contain at least 32 bytes of high-entropy random data and must be identical on every participant. Existing short tokens must be replaced on every computer before enabling `token` or `allowlist`. Update the Master, every Storage Node and every Client to the new protocol at the same time; older packages that send a static `packet.token` are not wire-compatible. It is never sent over Rednet. Each authenticated packet includes a UTC timestamp in milliseconds, the sender's computer ID, a unique request ID, the Rednet protocol name and the complete packet contents. CCryptoLib derives a 32-byte BLAKE3 key from the configured secret and computes a keyed BLAKE3 digest. Receivers verify the digest, sender ID and timestamp, then reject duplicate request IDs. The default accepted clock difference is 60 seconds; set `security.window_ms` to a value from 1000 to 300000 if the network needs a different window. Keep participant clocks synchronized. The duplicate-request cache is kept in memory by each receiver. Timestamp checks reject packets outside the configured window; a receiver restart clears its in-memory replay cache, so a captured packet may be replayed during the remaining valid window after that receiver restarts.

In authenticated modes, a Storage Node accepts `put`, `get`, `delete` and status requests only from the computer ID configured as its `master_id`. This prevents a Client that knows the shared token from issuing direct storage RPCs to a node. Use `allowlist` when you also need per-Client and per-Node admission control. See the [administration guide](docs/NETWORK-SECURITY-ADMINISTRATION.md) for the complete trust model.

The BLAKE3 implementation is vendored from [CCryptoLib](https://github.com/migeyel/ccryptolib) under its MIT license. Its `blake3.lua`, `internal/packing.lua` and `internal/util.lua` files are stored under `vendor/ccryptolib`.

Rednet still does not encrypt traffic. The digest authenticates packet contents and helps prevent replay within the timestamp window, but observers can still read file contents and metadata. This is not a replacement for an encrypted transport.

## RAID-0 semantics

RAID-0 stripes file data across available storage nodes. It improves aggregate capacity and throughput, but has no redundancy. Losing one participating disk/node can make files incomplete or unavailable. Keep independent backups.

The implementation uses a configurable chunk size and records the node and chunk placement in the master metadata. A file write is staged as temporary chunks and published in metadata only after every chunk is written successfully. The metadata database lives on the master computer at `.ccraid/metadata.db`. Back it up together with the storage media. Without this file, the chunk placement map is lost.

## Locking

The master uses FIFO, cooperative exclusive locks per file. Conflicting operations wait for the lock to be released. They do not fail with a "busy" error. Reads and writes to the same file are serialized to keep the first implementation predictable. Lock waits are bounded only by the optional configured timeout (zero means wait indefinitely).

## Limitations

This is a CC:Tweaked application-level file store, not a block device and not a native Windows/Linux mount. The filesystem hook operates inside Lua environments. Direct Rednet access uses `client.lua`. The first version uses RAID-0 only.
