#!/usr/bin/env ruby
# Writes Docs/api.puml, a PlantUML diagram of the API, from the OpenAPI spec.
# Each operation and each schema is a PlantUML map. Run this again when the spec changes.
require "yaml"

root = File.expand_path("..", __dir__)
SPEC = YAML.load_file("#{root}/Sources/App/openapi.yaml")
SCHEMAS = SPEC["components"]["schemas"]

def resolve(node)
  return node unless node["$ref"]
  resolve(node["$ref"].delete_prefix("#/").split("/").reduce(SPEC) { |found, key| found.fetch(key) })
end

def ref_name(schema)
  schema["$ref"]&.split("/")&.last
end

# Schemas with their own map. The others, such as UUID, are written where they are used.
def mapped?(name)
  name && (SCHEMAS.fetch(name)["type"] == "object" || SCHEMAS.fetch(name).key?("enum"))
end

def type(schema)
  name = ref_name(schema)
  return name if mapped?(name)
  schema = resolve(schema)
  case schema["type"]
  when "array" then "[#{type(schema["items"])}]"
  when "object" then "{ #{fields(schema).map { |key, value| "#{key}: #{value}" }.join(", ")} }"
  else [name || schema["format"] || schema["type"], limits(schema)].compact.join(" ")
  end
end

def limits(schema)
  low = schema["minimum"] || schema["minLength"]
  high = schema["maximum"] || schema["maxLength"]
  unit = " chars" if schema["minLength"] || schema["maxLength"]
  return schema["pattern"] unless low || high
  return "(#{low}+#{unit})" unless high
  low ? "(#{low}–#{high}#{unit})" : "(up to #{high}#{unit})"
end

def fields(schema)
  required = schema["required"] || []
  schema["properties"].map { |key, value| [required.include?(key) ? key : "#{key}?", type(value)] }
end

# The name of the mapped schema that a value is, or is a list of.
def target(schema)
  name = ref_name(schema.fetch("items", schema))
  name if mapped?(name)
end

def map(title, id, rows)
  ["map \"#{title}\" as #{id} {", *rows.map { |key, value| "  #{key} => #{value}" }, "}", ""]
end

links = []

operations = SPEC["paths"].flat_map do |path, methods|
  methods.map do |method, operation|
    id = operation["operationId"]
    rows = [["operation", id], ["login", operation["security"] == [] ? "not needed" : "Bearer token"]]
    (operation["parameters"] || []).map { |parameter| resolve(parameter) }.each do |parameter|
      name = parameter["required"] ? parameter["name"] : "#{parameter["name"]}?"
      rows << ["#{parameter["in"]} #{name}", type(parameter["schema"])]
    end
    if (body = operation["requestBody"])
      schema = body["content"].values.first["schema"]
      rows << ["body", type(schema)]
      links << "#{id}::body --> #{target(schema)}" if target(schema)
    end
    success, errors = operation["responses"].sort.partition { |status, _| status.start_with?("2") }
    success.each do |status, response|
      media, content = resolve(response)["content"]&.first
      if media == "text/event-stream"
        # The spec can only describe the events in words, so take the schemas from there.
        events = operation["description"].scan(/`(\w+)`/).flatten.uniq.select { |name| SCHEMAS.key?(name) }
        rows << [status, "stream of #{events.join(", ")}"]
        events.each { |name| links << "#{id}::#{status} ..> #{name}" }
      else
        rows << [status, content ? type(content["schema"]) : "no content"]
        links << "#{id}::#{status} --> #{target(content["schema"])}" if content && target(content["schema"])
      end
    end
    rows << ["errors", errors.map(&:first).join(", ")] unless errors.empty?
    [operation["tags"].first, map("#{method.upcase} #{path}", id, rows)]
  end
end

schemas = SCHEMAS.select { |name, _| mapped?(name) }.flat_map do |name, schema|
  next map(name, name, [["one of", schema["enum"].join(", ")]]) if schema["enum"]
  schema["properties"].each { |key, value| links << "#{name}::#{key} --> #{target(value)}" if target(value) }
  map(name, name, fields(schema))
end

groups = SPEC["tags"].flat_map do |tag|
  maps = operations.select { |name, _| name == tag["name"] }.flat_map(&:last)
  ["package \"#{tag["name"]}\" {", *maps, "}", ""]
end

File.write("#{root}/Docs/api.puml", [
  "@startuml api",
  "' Generated from Sources/App/openapi.yaml by Scripts/build-api-diagram.rb. Do not edit.",
  "title #{SPEC["info"]["title"]} #{SPEC["info"]["version"]}",
  "",
  "left to right direction",
  "skinparam nodesep 20",
  "skinparam ranksep 120",
  "",
  "' Names ending in ? are optional. Every error with a body is an Error.",
  "",
  *groups, *schemas, *links, "", "@enduml", "",
].join("\n"))
