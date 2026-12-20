-- Misbehaves on purpose: the host and other plugins must keep working.

local attacks = {
  ["endless loop"] = function()
    while true do pcall(function() while true do end end) end
  end,
  -- Never leaves C code: only killing the process helps.
  ["stuck in C"] = function() string.rep("", 1e15) end,
  -- Requested in plugin.json, but not approved.
  ["steal cloud keys"] = function() host.http.get("https://169.254.169.254/") end,
  ["fill the disk"] = function()
    for i = 1, 100 do host.storage.set("junk" .. i, ("x"):rep(100000)) end
  end,
  ["flood"] = function()
    while true do host.storage.get("x") end
  end,
}

host.on("attack", function(name) attacks[name]() end)
