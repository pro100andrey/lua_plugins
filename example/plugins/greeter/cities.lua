local cities = {}

function cities.parse(text)
  return text:match("^!weather%s+(.+)$")
end

return cities
