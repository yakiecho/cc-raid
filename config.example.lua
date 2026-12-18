return {
  role = "master", -- master | node | client
  protocol = "ccraid-v1",
  chunk_size = 16384,
  worker_count = 4,
  lock_timeout = 0,
  request_timeout = 30,
  query_timeout = 2.5,
  connect_timeout = 2.5,
  startup_delay = 3, -- minimum response window for the one startup Master handshake
  security = {
    mode = "token", -- off | token | allowlist
    token = "CHANGE-THIS-TO-A-LONG-RANDOM-SECRET",
    allowed_ids = {}, -- client computer IDs, master-side allowlist
    allowed_node_ids = {}, -- storage node computer IDs, master-side allowlist
    admin_ids = {}, -- client computer IDs allowed to run admin.lua commands
  },
  filesystem = {
    enabled = true,
    mode = "transparent", -- transparent | strict | disabled
    mountpoint = "/raid",
  },
  master_id = 0, -- set on clients and storage nodes
  node_id = nil, -- optional stable ID on storage nodes
}
