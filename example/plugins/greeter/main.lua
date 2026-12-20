-- Counts messages per user and replies to "!weather <city>".

local cities = require("cities")

host.on("message", function(msg)
  local key = "count:" .. msg.user
  local count = (host.storage.get(key) or 0) + 1
  host.storage.set(key, count)

  local city = msg.text:match("^!weather%s+(.+)$")
  if city then
    local ok, result = pcall(cities.temperature, city)
    if not ok then
      print("weather failed: " .. result)
      return { reply = "no data for " .. city }
    end
    return { reply = ("%s: %.1f°C"):format(city, result) }
  end

  return { reply = ("hi, %s (message #%d)"):format(msg.user, count) }
end)

print("loaded, version " .. host.version)
