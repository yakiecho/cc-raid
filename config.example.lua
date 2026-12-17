return {
  role = "master", -- master | node | client
  protocol = "ccraid-v1",
  chunk_size = 16384,
  worker_count = 4,
  lock_timeout = 0, -- seconds; 0 waits indefinitely
  security = {
    mode = "token", -- off | token | allowlist
    token = "CHANGE-THIS-TO-A-LONG-RANDOM-SECRET",
    allowed_ids = {}, -- used by allowlist, e.g. { 12, 14 }
  },
  master_id = 0, -- set on clients
  node_id = nil, -- optional stable ID on storage nodes
}
