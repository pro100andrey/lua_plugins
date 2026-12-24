local cities = {
  berlin = { 52.52, 13.41 },
  tokyo = { 35.68, 139.69 },
}

local url = "https://api.open-meteo.com/v1/forecast"
  .. "?latitude=%.2f&longitude=%.2f&current=temperature_2m"

local M = {}

-- Async on the Dart side, looks synchronous here.
function M.temperature(name)
  local place = cities[name:lower()] or error("unknown city " .. name, 0)
  local response = host.http.get(url:format(place[1], place[2]))
  if response.status ~= 200 then error("HTTP " .. response.status, 0) end
  return host.json.decode(response.body).current.temperature_2m
end

return M
