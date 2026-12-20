-- Counts messages per user and replies to "!weather <city>".

local cities = require("cities")

host.on("message", function(msg)
  local key = "count:" .. msg.user
  local count = (host.storage.get(key) or 0) + 1
  host.storage.set(key, count)

  local city = cities.parse(msg.text)
  if city then
    -- Async on the Dart side, looks synchronous here.
    local ok, weather = pcall(host.http.weather, city)
    if not ok then
      print("request failed: " .. weather)
      return { reply = "no data for " .. city }
    end
    return { reply = ("%s: %d°C"):format(city, weather.temp) }
  end

  return { reply = ("hi, %s (message #%d)"):format(msg.user, count) }
end)

print("loaded, version " .. host.version)
