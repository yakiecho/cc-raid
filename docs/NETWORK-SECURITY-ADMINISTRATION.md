# CC-RAID: Network, Security, and Administration

This guide explains how to connect the Master, Storage Nodes, and Clients, configure authentication, and use the administration commands.

## 1. Computer Roles

| Role | Responsibility | Local hardware |
|---|---|---|
| Master | Receives client requests, stores the file map, and distributes data chunks | Modem and local storage for `.ccraid/metadata.db` |
| Storage Node | Stores RAID data on disks physically attached to that computer | Modem and one or more Disk Drives with data disks |
| Client | Mounts the RAID filesystem or uses the client API | Modem |

The Master does not access Storage Node disks directly. Each Storage Node manages its own disks locally and exchanges data with the Master over Rednet.

## 2. Network Topology

All CC-RAID communication uses Rednet. The physical network can be wireless or wired, but every participating computer must have its own modem peripheral connected and opened with `rednet.open`.

```text
             Storage Node #1                 Storage Node #2
          +---------------------+          +---------------------+
          | Computer            |          | Computer            |
          | Disk Drive(s)       |          | Disk Drive(s)       |
          | [Wired/Wireless     |          | [Wired/Wireless     |
          |  Modem]             |          |  Modem]             |
          +----------+----------+          +----------+----------+
                     |                                |
                     | Rednet: ccraid-node-v1         |
                     | hello broadcast / RPC         |
                     +---------------+----------------+
                                     |
                               +-----v------+
                               |   MASTER   |
                               |  Modem     |
                               | metadata   |
                               | RAID map   |
                               +-----+------+
                                     |
                       Rednet: ccraid-v1 / signed RPC
                                     |
                               +-----v------+
                               |   CLIENT   |
                               |  Modem     |
                               | /raid      |
                               | admin.lua  |
                               +------------+
```

Communication flow:

- A Storage Node sends `hello` announcements to the Master over `ccraid-node-v1`. These announcements include the node ID, disk count, and disk verification results.
- The Master sends addressed RPC requests to Storage Nodes over `ccraid-node-v1`, including status checks and chunk read, write, and delete operations.
- A Client sends filesystem and administration requests to the Master using the protocol configured in `config.protocol` (default: `ccraid-v1`).
- Replies use the corresponding protocols with the `-reply` suffix.

A Client must never communicate with a Storage Node directly. The Master does not expose disk addresses to Clients and does not use remote peripheral calls to access Storage Node disks.

## 3. Physical Network Setup

### Option A: Wireless Modems

1. Install a Wireless Modem on every participating computer: the Master, each Storage Node, and each Client.
2. Make sure all modems are within communication range.
3. Open Rednet on every computer. CC-RAID does this automatically when it starts.
4. Do not call `rednet.close` on the modem while CC-RAID is running.

A standard Wireless Modem has a limited range. The current CC:Tweaked documentation specifies 64 blocks at normal altitude. Above Y=96, the range increases up to 384 blocks. An Ender Modem does not have this range limitation and can connect across dimensions. Actual limits may depend on the Minecraft version and server modifications.

### Option B: Wired Modems and Networking Cables

1. Install a Wired Modem on every participating computer.
2. Connect the modems into one continuous network using Networking Cables.
3. Make sure every modem is part of the same cable network.
4. Start CC-RAID on each computer.

A Wired Modem exchanges messages with other Wired Modems on the same cable network. The cable replaces the wireless link as the physical transport, but it does not replace Rednet or bypass packet authentication.

Connecting computers with cables is not enough by itself. Every participant still needs a connected modem that CC-RAID can open.

### Keep Network Transport Separate from Data Access

Wired Modems can expose remote peripherals through the wired network. CC-RAID does not use this feature to access Storage Node disks.

Do not mount a Storage Node disk directly on a Client. Do not use `peripheral.callRemote` to bypass the Master. Do not run an alternative chunk handler outside the CC-RAID protocol. Such access bypasses computer ID checks, packet authentication, ACL rules, and the central record of data placement.

A wired network must carry CC-RAID Rednet packets. Data access must still follow this path:

`Client -> Rednet -> Master -> Rednet -> Storage Node`

## 4. Installation and Configuration

Run the installer on every Master, Storage Node, and Client computer:

```sh
wget https://cdn.jsdelivr.net/gh/yakiecho/cc-raid@main/install.lua install.lua
install.lua
```

The installer uses jsDelivr by default. To download the package files from GitHub instead, run:

```sh
install.lua --github
```

The installer reads the current GitHub commit and recursive repository tree, then downloads the selected files from that exact commit. It verifies each downloaded file against the size reported by GitHub. Files are staged in `/usr/lib/ccraid.installing`; the active `/usr/lib/ccraid` directory is replaced only after the downloads complete.

When updating an existing installation, the installer preserves the current `config.lua` values and adds missing defaults from `config.example.lua`. It does not replace the computer's root `startup.lua`. If a Radiance Client unit already exists, the installer stops it before replacing the package and offers to start it again after the update. The unit's enabled/disabled state is preserved. On a fresh installation, it offers to run `/usr/lib/ccraid/setup.lua` to configure the computer role and security settings.

Install or update every participant to the same CC-RAID revision. Configure the Master first, then the Storage Nodes, and finally the Clients.

### Master

Select or configure:

- `role = "master"`
- `security.mode = "allowlist"` to enforce explicit Client and Storage Node lists
- A shared `security.token` containing at least 32 bytes
- The IDs of all Storage Nodes in the Node IDs list
- The IDs of all permitted Clients in the Client IDs list
- The IDs of administrative Clients in the Administrator IDs list

In `allowlist` mode, an administrator's Client ID must appear in both `allowed_ids` and `admin_ids`. Setup automatically adds the entered Administrator IDs to the allowed Client list.

The relevant part of a Master configuration looks like this:

```lua
security = {
  mode = "allowlist",
  token = "YOUR_LONG_RANDOM_SECRET",
  allowed_ids = { 31, 32 },
  allowed_node_ids = { 11, 12 },
  admin_ids = { 31 }
}
```

The IDs above are examples. Replace them with the actual computer IDs in your network. To find a computer's ID, open its Lua shell by running `lua`, then execute:

```lua
print(os.getComputerID())
```

If the Master is already configured and you are adding administration support, do not run `setup.lua` again. It generates a new configuration file and may overwrite your existing settings. Add the `admin_ids` field inside the existing `security` table in `config.lua`. In `allowlist` mode, the same ID must also be present in `allowed_ids`:

```lua
security = {
  -- Keep all other existing fields unchanged.
  allowed_ids = { 31, 32 },
  admin_ids = { 31 }
}
```

Restart the Master after editing the configuration manually.

### Storage Node

On every computer that has disk drives:

- Set `role = "node"`.
- Set `master_id` to the Master's computer ID.
- Use the same `security.mode` as the Master.
- Use the same `security.token` as the Master.
- Attach one or more Disk Drives containing data disks.

In both authenticated modes (`token` and `allowlist`), a Storage Node accepts control packets only from the computer whose ID is configured as `master_id`. In `allowlist` mode, the Master must also list the node ID in `security.allowed_node_ids`.

Every physical disk must provide its own accessible filesystem. The data disk must be inserted into a Disk Drive; having it in the computer's inventory is not sufficient.

### Client

On every Client:

- Set `role = "client"`.
- Set `master_id` to the Master's computer ID.
- Use the same `security.mode` and `security.token` as the Master.
- For normal access, add the Client ID to `allowed_ids` on the Master.
- For administration commands, also add the Client ID to `admin_ids`.

Run administration commands from a Client computer. The `admin.lua` file must be installed with the rest of the package in `/usr/lib/ccraid`.

### Radiance Client

If the installer detects the Radiance Service Manager, it installs the unit file at:

```text
/etc/radiance/services/ccraid-client.service
```

Configure the computer with `role = "client"` in `/usr/lib/ccraid/config.lua`. Then enable the service:

```sh
systemctl daemon-reload
systemctl enable ccraid-client
systemctl status ccraid-client
```

The service manager launches `/usr/lib/ccraid/ccraid-client-service.lua` in a managed Multishell tab. The script loads `unfs.lua`, which installs the filesystem hooks in the shared CraftOS runtime. Enabling the unit starts it immediately and makes it start with Radiance. Stopping the service calls `UnFS.uninstall()` and restores the original filesystem functions.

Use the service manager to control the Client:

```sh
systemctl start ccraid-client
systemctl stop ccraid-client
systemctl restart ccraid-client
systemctl disable ccraid-client
```

Do not also run `/usr/lib/ccraid/startup.lua` as a standalone Client startup entry on the same Radiance computer. The service owns the Client filesystem hook. The installer only adds the unit file; it does not modify Radiance's service manager, BIOS, or core files.

### Startup Order

For Master and Storage Node computers, run `/usr/lib/ccraid/startup.lua` from the existing startup sequence or start it manually. On a standalone Client, run the same entrypoint from its startup sequence. On a Radiance Client, use the service described above instead.

1. Start the Master.
2. Start every Storage Node.
3. Wait for the Storage Nodes to announce themselves and for the Master to register them.
4. Start the Client service or standalone Client runtime. The Client performs one startup check against the Master.

A Storage Node sends an announcement every 5 seconds. The Master considers its status stale after 15 seconds without an announcement.

## 5. Security Modes

### `off`

Authentication is disabled. Any participant on the Rednet network can send requests. Remote administration is disabled in this mode. Do not use it on a shared or untrusted network.

### `token`

Every packet is authenticated with a shared secret using keyed BLAKE3. The receiver also checks the sender ID, timestamp, and request ID to detect replayed requests.

Any computer that knows the shared secret can make normal Client requests in this mode. The `admin_ids` list separately restricts administration commands. The `allowed_ids` and `allowed_node_ids` lists do not act as access-control lists in `token` mode.

### `allowlist`

In addition to checking the packet signature, the Master checks:

- Client IDs against `allowed_ids`
- Storage Node IDs against `allowed_node_ids`
- The sender of control packets received by a Storage Node against its configured `master_id`
- Administrator IDs against `admin_ids`

Use `allowlist` for networks with multiple participants.

Administration is available only when `token` or `allowlist` authentication is enabled and the requesting Client ID is present in `admin_ids`. Knowing the shared token alone does not grant administrator permissions.

The BLAKE3 signature verifies packet authenticity and integrity, but it does not encrypt packet contents. Rednet does not provide confidentiality: other network participants may be able to inspect traffic. Do not send secrets over this network if they must remain hidden from network observers.

## 6. Administration

Run these commands on a Client computer whose ID is listed in `security.admin_ids` on the Master.

General syntax:

```sh
/usr/lib/ccraid/admin.lua <command> [argument]
```

### Status and Diagnostics

| Command | Description |
|---|---|
| `admin.lua status` | Shows Master and array status, node and client counts, capacity, and storage usage |
| `admin.lua nodes` | Lists registered Storage Nodes and their status |
| `admin.lua clients` | Lists Clients, activity, request counts, ACL access, and administrator permissions |
| `admin.lua access` | Shows the current allowed Client, Storage Node, and administrator ID lists |
| `admin.lua node <id>` | Requests node status and immediately repeats the disk marker checks on all its disks |
| `admin.lua verify-node <id>` | Alias for `node` |

The `clients` command lists IDs that have already sent successful authenticated requests. A Client is considered active if it sent a request within the last 120 seconds. This is not a continuous heartbeat.

The `node <id>` check writes and reads a hidden verification file on every disk attached to the Storage Node. It can detect a missing, inaccessible, or read-only disk.

### Client Access Management

These commands work in `allowlist` mode.

| Command | Description |
|---|---|
| `admin.lua allow-client <id>` | Adds the ID to `security.allowed_ids` |
| `admin.lua deny-client <id>` | Removes the ID from the Client and administrator lists |

The `deny-client` command does not allow the currently authenticated administrator to revoke their own access.

### Administrator Management

| Command | Description |
|---|---|
| `admin.lua grant-admin <id>` | Adds the ID to `security.admin_ids` |
| `admin.lua revoke-admin <id>` | Removes the ID from `security.admin_ids` |

In `allowlist` mode, `grant-admin` also adds the ID to `allowed_ids`. The last administrator cannot be removed. `revoke-admin` removes administrator permissions but leaves normal Client access intact.

### Storage Node Management

These commands work in `allowlist` mode.

| Command | Description |
|---|---|
| `admin.lua allow-node <id>` | Adds the ID to `security.allowed_node_ids` |
| `admin.lua deny-node <id>` | Removes the node from the allowed announcement list and new data allocation, and marks its status as unavailable |

The `deny-node` command prevents new chunks from being allocated to that node. It does not remove the node from existing file metadata or migrate its data. While the node remains physically accessible, the Master may still read chunks previously stored on it. If the node is powered off or its disks are lost, files with chunks on that node may become unavailable. Do not use this command as a safe Storage Node removal or migration procedure.

### Metadata Backup

`admin.lua backup` saves a copy of the Master's file-placement database in:

```text
.ccraid/backups/metadata-<timestamp>.db
```

This is a metadata backup, not a backup of the data stored on the disks. For a full recovery, separately back up the data under `.ccraid` on every Storage Node and the corresponding Master database. Keep these backups consistent with one another.

### Example

```sh
cd /usr/lib/ccraid
admin.lua status
admin.lua nodes
admin.lua node 11
admin.lua clients
admin.lua access
admin.lua grant-admin 32
admin.lua backup
```

You can also run the program using its full path:

```sh
/usr/lib/ccraid/admin.lua status
```

These commands send requests from the Client to the Master over the normal CC-RAID Rednet protocol. The Master validates the packet, sender ID, and administrator permissions before executing an operation. The Master signs and sends Storage Node requests separately. A Client cannot contact Storage Nodes through this administration interface or bypass the Master.

## 7. Connection Troubleshooting

If the Master does not detect a Storage Node:

1. Make sure both computers have a modem peripheral.
2. Check that the modems are connected by cable or are within wireless range.
3. Verify the Master's ID in the Node's `master_id` setting.
4. Check that `security.mode` and `security.token` match.
5. In `allowlist` mode, verify that the node ID is listed in `allowed_node_ids` on the Master.
6. Make sure `startup.lua` is running on the Node and that its Disk Drives contain data disks.
7. Run `admin.lua nodes`, then `admin.lua node <id>`.

If the Master rejects a Client:

1. Verify `master_id` in the Client configuration.
2. Check the shared secret and security mode.
3. In `allowlist` mode, verify that the Client ID is listed in `allowed_ids`.
4. If administration commands are required, verify that the ID is also listed in `admin_ids`.
5. Remember that a failed startup check leaves the Client Offline until its Lua runtime is restarted.

If disks fail verification, `admin.lua node <id>` shows the verified disk count and total capacity. Check the Disk Drive, the inserted data disk, and whether the disk filesystem is accessible.

## 8. Limitations

CC-RAID uses RAID-0. Data is not replicated. Failure of a single disk or node can make some files unavailable. Keep separate backups.

Do not run different Master and Storage Node versions in the same array. The current version requires Storage Node reports to include `verified_disks`. If this field is missing, the array status is considered incomplete.

CC:Tweaked documentation:

- [Rednet API](https://tweaked.cc/module/rednet.html)
- [Modem Peripheral](https://tweaked.cc/peripheral/modem.html)
