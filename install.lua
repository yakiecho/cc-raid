local USER = "yakiecho"
local REPO = "cc-raid"

local INSTALL_DIR = "/usr/lib/ccraid"
local STAGING_DIR = "/usr/lib/ccraid.installing"
local PREVIOUS_DIR = "/usr/lib/ccraid.previous"
local CONFIG_BACKUP = "/usr/lib/ccraid.config-backup.lua"

local SERVICE_DIR = "/etc/radiance/services"
local SERVICE_FILE = SERVICE_DIR .. "/ccraid-client.service"
local SERVICE_TEMP = SERVICE_FILE .. ".installing"
local SERVICE_PREVIOUS = SERVICE_FILE .. ".previous"

local API_BASE = ("https://api.github.com/repos/%s/%s"):format(USER, REPO)
local RAW_BASE = ("https://raw.githubusercontent.com/%s/%s/"):format(USER, REPO)
local CDN_BASE = ("https://cdn.jsdelivr.net/gh/%s/%s@"):format(USER, REPO)

local arguments = {...}
local useGithub = false
for _, argument in ipairs(arguments) do
  if argument == "--github" then useGithub = true end
end

local files = {}

local ROOT_FILES = {
  ["admin.lua"] = true,
  ["ccraid-client-service.lua"] = true,
  ["client.lua"] = true,
  ["config.example.lua"] = true,
  ["master.lua"] = true,
  ["node.lua"] = true,
  ["raid-shell.lua"] = true,
  ["raidfs.lua"] = true,
  ["setup.lua"] = true,
  ["startup.lua"] = true,
  ["unfs.lua"] = true,
  ["radiance/ccraid-client.service"] = true,
  ["docs/NETWORK-SECURITY-ADMINISTRATION.md"] = true,
}

local function includePath(path)
  if ROOT_FILES[path] then return true end
  return path:match("^lib/") ~= nil
    or path:match("^vendor/ccryptolib/") ~= nil
    or path:match("^tests/") ~= nil
end

local function setColors(fg, bg)
  term.setTextColor(fg or colors.white)
  term.setBackgroundColor(bg or colors.black)
end

local function writeAt(x, y, value, fg, bg, maxWidth)
  local screenW, screenH = term.getSize()
  if y < 1 or y > screenH or x > screenW then return end

  local text = tostring(value or "")
  local width = math.max(0, math.min(maxWidth or (screenW - x + 1), screenW - x + 1))
  setColors(fg, bg)
  term.setCursorPos(math.max(1, x), y)
  write(text:sub(1, width))
end

local function drawProgress(stage, detail, current, total, message)
  local screenW, screenH = term.getSize()
  local panelW = math.max(18, math.min(48, screenW - 2))
  local panelH = math.max(7, math.min(11, screenH - 2))
  panelW = math.min(panelW, screenW)
  panelH = math.min(panelH, screenH)

  local x = math.max(1, math.floor((screenW - panelW) / 2) + 1)
  local y = math.max(1, math.floor((screenH - panelH) / 2) + 1)
  local barW = math.max(1, panelW - 4)
  local barY = math.min(y + 6, y + panelH - 3)

  term.setBackgroundColor(colors.black)
  term.setTextColor(colors.white)
  term.clear()

  for row = y, y + panelH - 1 do
    writeAt(x, row, string.rep(" ", panelW), colors.white, colors.gray, panelW)
  end

  writeAt(x, y, "+" .. string.rep("-", math.max(0, panelW - 2)) .. "+",
    colors.cyan, colors.black, panelW)
  for row = y + 1, y + panelH - 2 do
    writeAt(x, row, "|", colors.cyan, colors.gray, 1)
    writeAt(x + panelW - 1, row, "|", colors.cyan, colors.gray, 1)
  end
  writeAt(x, y + panelH - 1,
    "+" .. string.rep("-", math.max(0, panelW - 2)) .. "+",
    colors.cyan, colors.black, panelW)

  writeAt(x + 2, y + 1, "CC-RAID INSTALLER", colors.cyan, colors.gray, panelW - 4)
  writeAt(x + 2, y + 2, tostring(stage or "INSTALLING"),
    colors.white, colors.gray, panelW - 4)
  writeAt(x + 2, y + 3, tostring(detail or ""),
    colors.lightGray, colors.gray, panelW - 4)

  local percent = total > 0 and math.max(0, math.min(1, current / total)) or 0
  local filled = math.floor(barW * percent)
  writeAt(x + 2, barY, string.rep(" ", barW), colors.white, colors.gray, barW)
  if filled > 0 then
    writeAt(x + 2, barY, string.rep(" ", filled), colors.white, colors.lime, filled)
  end
  if barY + 1 <= y + panelH - 2 then
    writeAt(x + 2, barY + 1,
      string.format("%d/%d files  %d%%", current or 0, total or 0, math.floor(percent * 100)),
      colors.white, colors.gray, barW)
  end
  if message then
    writeAt(x + 2, y + panelH - 2, message, colors.lightGray, colors.gray, panelW - 4)
  end
end

local function ensureDirectory(path)
  if path == "" or path == "/" or fs.exists(path) then return end
  ensureDirectory(fs.getDir(path))
  fs.makeDir(path)
end

local function readFile(path)
  if not fs.exists(path) or fs.isDir(path) then return nil end
  local handle = fs.open(path, "r")
  if not handle then return nil end
  local ok, value = pcall(handle.readAll)
  pcall(handle.close)
  if not ok then error("Cannot read " .. path .. ": " .. tostring(value), 0) end
  return value
end

local function writeFile(path, value)
  ensureDirectory(fs.getDir(path))
  local handle, reason = fs.open(path, "w")
  if not handle then
    error("Cannot write " .. path .. ": " .. tostring(reason), 0)
  end

  local ok, writeError = pcall(handle.write, value)
  pcall(handle.close)
  if not ok then error("Cannot save " .. path .. ": " .. tostring(writeError), 0) end
end

local function requestBody(url, label)
  local response, reason = http.get(url)
  if not response then
    error((label or "HTTP request failed") .. ": " .. tostring(reason or url), 0)
  end

  if type(response.getResponseCode) == "function" then
    local code = response.getResponseCode()
    if type(code) == "number" and (code < 200 or code >= 300) then
      pcall(response.close)
      error((label or "HTTP request failed") .. ": HTTP " .. tostring(code), 0)
    end
  end

  local ok, body = pcall(response.readAll)
  pcall(response.close)
  if not ok or type(body) ~= "string" then
    error("Cannot read response from " .. tostring(label or url) .. ": " .. tostring(body), 0)
  end
  return body
end

local function requestJson(url, label)
  local body = requestBody(url, label)
  local ok, data = pcall(textutils.unserializeJSON, body)
  if not ok or type(data) ~= "table" then
    error("Invalid JSON response from " .. tostring(label or url), 0)
  end
  return data
end

local function removePath(path)
  if fs.exists(path) then fs.delete(path) end
end

local function collectRepositoryFiles()
  drawProgress("READING REPOSITORY", "Reading the current GitHub tree", 0, 0)
  local commit = requestJson(API_BASE .. "/commits/main", "GitHub commit")
  if type(commit.sha) ~= "string" or type(commit.commit) ~= "table"
    or type(commit.commit.tree) ~= "table" or type(commit.commit.tree.sha) ~= "string" then
    error("GitHub returned an invalid commit/tree response", 0)
  end

  local tree = requestJson(
    API_BASE .. "/git/trees/" .. commit.commit.tree.sha .. "?recursive=1",
    "GitHub recursive tree"
  )
  if type(tree.tree) ~= "table" or tree.truncated == true then
    error("GitHub returned an incomplete repository file list", 0)
  end

  local result = {}
  for _, entry in ipairs(tree.tree) do
    if entry.type == "blob" and type(entry.path) == "string" and includePath(entry.path) then
      result[#result + 1] = {
        path = entry.path,
        sha = entry.sha,
        size = tonumber(entry.size) or 0
      }
    end
  end

  if #result == 0 then error("GitHub returned no CC-RAID runtime files", 0) end
  table.sort(result, function(a, b) return a.path < b.path end)
  return commit.sha, result
end

local function downloadRepositoryFiles(source)
  local sourceRef, entries = collectRepositoryFiles()
  files = entries

  local total = #entries
  local baseUrl = source == "github"
    and (RAW_BASE .. sourceRef .. "/")
    or (CDN_BASE .. sourceRef .. "/")

  for index, item in ipairs(entries) do
    drawProgress(
      source == "github" and "GITHUB DOWNLOAD" or "CDN DOWNLOAD",
      item.path, index - 1, total,
      string.format("%d/%d files", index - 1, total)
    )

    local url = baseUrl .. item.path
    if source == "github" then url = url .. "?v=" .. tostring(item.sha) end

    local body = requestBody(url, source .. " download failed: " .. item.path)
    if item.size > 0 and #body ~= item.size then
      error("Size mismatch for " .. item.path .. ": expected "
        .. tostring(item.size) .. ", received " .. tostring(#body), 0)
    end

    writeFile(fs.combine(STAGING_DIR, item.path), body)
    drawProgress(
      source == "github" and "GITHUB DOWNLOAD" or "CDN DOWNLOAD",
      item.path, index, total, string.format("%d/%d files", index, total)
    )
    sleep(0)
  end

  return sourceRef
end

local function backupConfig()
  removePath(CONFIG_BACKUP)
  local currentConfig = fs.combine(INSTALL_DIR, "config.lua")
  if fs.exists(currentConfig) then
    drawProgress("BACKING UP SETTINGS", "Preserving the current config.lua", 0, #files)
    fs.copy(currentConfig, CONFIG_BACKUP)
    return true
  end
  return false
end

local function mergeExistingConfig(defaults, existing)
  for key, value in pairs(existing) do
    if type(defaults[key]) == "table" and type(value) == "table" then
      mergeExistingConfig(defaults[key], value)
    else
      defaults[key] = value
    end
  end
end

local function migrateConfig()
  if not fs.exists(CONFIG_BACKUP) then return false end

  local defaultsPath = fs.combine(STAGING_DIR, "config.example.lua")
  local oldOk, oldConfig = pcall(dofile, CONFIG_BACKUP)
  local newOk, newConfig = pcall(dofile, defaultsPath)

  if not oldOk or type(oldConfig) ~= "table" then
    error("The existing config.lua is invalid. The previous installation was not changed.", 0)
  end
  if not newOk or type(newConfig) ~= "table" then
    error("The downloaded config.example.lua is invalid.", 0)
  end

  drawProgress("MIGRATING SETTINGS", "Adding new defaults and preserving existing values",
    #files, #files)
  mergeExistingConfig(newConfig, oldConfig)
  writeFile(fs.combine(STAGING_DIR, "config.lua"),
    "return " .. textutils.serialize(newConfig) .. "\n")
  return true
end

local function swapInstallation()
  removePath(PREVIOUS_DIR)
  local movedOld = false

  if fs.exists(INSTALL_DIR) then
    local ok, reason = pcall(fs.move, INSTALL_DIR, PREVIOUS_DIR)
    if not ok then error("Cannot move the current installation: " .. tostring(reason), 0) end
    movedOld = true
  end

  local ok, reason = pcall(fs.move, STAGING_DIR, INSTALL_DIR)
  if not ok then
    if movedOld and fs.exists(PREVIOUS_DIR) then
      local restoreOk, restoreError = pcall(fs.move, PREVIOUS_DIR, INSTALL_DIR)
      if not restoreOk then
        error("Install failed and the previous installation could not be restored: "
          .. tostring(restoreError), 0)
      end
    end
    error("Cannot activate the downloaded CC-RAID folder: " .. tostring(reason), 0)
  end

  removePath(PREVIOUS_DIR)
end

local function isRadianceInstalled()
  return fs.exists("/usr/bin/radiance-service-manager.lua")
    and fs.exists("/usr/bin/radiance-service-runner.lua")
    and fs.exists(SERVICE_DIR)
end

local function installRadianceUnit()
  if not isRadianceInstalled() then return false end

  local templatePath = fs.combine(INSTALL_DIR, "radiance/ccraid-client.service")
  local template = readFile(templatePath)
  if type(template) ~= "string" or template == "" then
    error("Radiance was detected, but the CC-RAID service unit is missing.", 0)
  end

  ensureDirectory(SERVICE_DIR)
  removePath(SERVICE_PREVIOUS)
  removePath(SERVICE_TEMP)
  writeFile(SERVICE_TEMP, template)

  local movedOld = false
  if fs.exists(SERVICE_FILE) then
    local ok, reason = pcall(fs.move, SERVICE_FILE, SERVICE_PREVIOUS)
    if not ok then
      removePath(SERVICE_TEMP)
      error("Cannot back up the existing Radiance service unit: " .. tostring(reason), 0)
    end
    movedOld = true
  end

  local ok, reason = pcall(fs.move, SERVICE_TEMP, SERVICE_FILE)
  if not ok then
    if movedOld and fs.exists(SERVICE_PREVIOUS) then
      pcall(fs.move, SERVICE_PREVIOUS, SERVICE_FILE)
    end
    error("Cannot install the Radiance service unit: " .. tostring(reason), 0)
  end

  removePath(SERVICE_PREVIOUS)
  return true
end

local function askYesNo(prompt, default)
  write(prompt .. (default and " [Y/n]: " or " [y/N]: "))
  local answer = read()
  answer = answer and answer:lower():match("^%s*(.-)%s*$") or ""
  if answer == "" then return default end
  return answer == "y" or answer == "yes"
end

local function loadInstalledConfig()
  local path = fs.combine(INSTALL_DIR, "config.lua")
  if not fs.exists(path) then return nil end
  local ok, value = pcall(dofile, path)
  if ok and type(value) == "table" then return value end
  return nil
end

local function configureAfterInstall(hadConfig, radianceInstalled, radianceUnitInstalled,
  hadServiceUnit, serviceStopped)
  term.setBackgroundColor(colors.black)
  term.setTextColor(colors.white)
  term.clear()
  term.setCursorPos(1, 1)

  if not hadConfig then
    print("")
    print("CC-RAID has been installed. No config.lua existed before installation.")
    if askYesNo("Run the role and security setup now?", true) then
      if not shell.run(fs.combine(INSTALL_DIR, "setup.lua")) then
        printError("Setup did not complete. Run /usr/lib/ccraid/setup.lua manually.")
        return
      end
    else
      print("Run /usr/lib/ccraid/setup.lua before starting CC-RAID.")
      return
    end
  end

  if not radianceInstalled or not radianceUnitInstalled then return end

  local config = loadInstalledConfig()
  if not config or config.role ~= "client" then return end

  print("")
  print("Radiance was detected. The ccraid-client.service unit is installed.")

  if not shell.run("systemctl", "daemon-reload") then
    printError("Could not reload Radiance units. Run: systemctl daemon-reload")
    return
  end

  if serviceStopped then
    print("The existing Client service was stopped while the package was updated.")
    if askYesNo("Start ccraid-client again now?", true) then
      if not shell.run("systemctl", "start", "ccraid-client") then
        printError("Could not start the service. Run: systemctl start ccraid-client")
        return
      end
      print("CC-RAID client service started. Its enable state was preserved.")
    else
      print("The service remains stopped. Its enable state was not changed.")
    end
  elseif not hadServiceUnit then
    print("Enabling the service starts it now and makes it start with Radiance.")
    if askYesNo("Enable and start ccraid-client?", true) then
      if not shell.run("systemctl", "enable", "ccraid-client") then
        printError("Could not enable the service. Run: systemctl enable ccraid-client")
        return
      end
      print("CC-RAID client service enabled.")
    else
      print("To enable it later, run: systemctl enable ccraid-client")
    end
  end
end

local function install()
  ensureDirectory("/usr/lib")
  removePath(STAGING_DIR)
  ensureDirectory(STAGING_DIR)

  local hadConfig = backupConfig()
  local radianceBefore = isRadianceInstalled()
  local hadServiceUnit = radianceBefore and fs.exists(SERVICE_FILE)
  local source = useGithub and "github" or "jsdelivr"
  local sourceRef = downloadRepositoryFiles(source)

  migrateConfig()

  local serviceStopped = false
  if hadServiceUnit then
    drawProgress("STOPPING RADIANCE SERVICE", "Stopping ccraid-client before replacing its files",
      #files, #files)
    if not shell.run("systemctl", "stop", "ccraid-client") then
      error("Could not stop ccraid-client. Stop the service manually and run the installer again.", 0)
    end
    serviceStopped = true
  end

  drawProgress("ACTIVATING", "Replacing the package without touching other startup files",
    #files, #files)
  swapInstallation()
  removePath(CONFIG_BACKUP)

  local radianceInstalled = isRadianceInstalled()
  local radianceUnitInstalled = false
  local radianceUnitError = nil
  if radianceInstalled then
    drawProgress("RADIANCE INTEGRATION", "Installing ccraid-client.service",
      #files, #files)
    local unitOk, unitResult = pcall(installRadianceUnit)
    if unitOk then
      radianceUnitInstalled = unitResult == true
    else
      radianceUnitError = tostring(unitResult)
    end
  end

  drawProgress("INSTALLATION COMPLETE",
    source .. " / " .. sourceRef:sub(1, 7),
    #files, #files,
    radianceUnitInstalled and "Installed; Radiance service unit registered."
      or "Installed into /usr/lib/ccraid."
  )

  configureAfterInstall(hadConfig, radianceInstalled, radianceUnitInstalled,
    hadServiceUnit, serviceStopped)
  if radianceUnitError then
    print("Radiance unit error: " .. radianceUnitError)
    print("The package is installed. Restore the service unit manually if needed.")
  end
  print("")
  print("CC-RAID installation finished. No reboot is required.")
end

local ok, reason = pcall(install)
if not ok then
  removePath(STAGING_DIR)
  removePath(CONFIG_BACKUP)
  drawProgress("INSTALLATION FAILED", tostring(reason or "Unknown error"),
    0, 0, "The previous CC-RAID installation was kept when possible.")
  printError(tostring(reason or "Unknown error"))
end
