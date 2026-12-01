require 'yaml'

root = File.expand_path('../..', __dir__)
contract = YAML.load_file(File.join(root, 'docs/nas/02-api-contract.yaml'))
httpapi = Dir.glob(File.join(root, 'backend/internal/httpapi/*.go')).reject { |file| file.end_with?('_test.go') }
server = File.join(root, 'backend/internal/platform/server.go')
source = (httpapi + [server]).map { |file| File.read(file) }.join("\n")

# Read explicit registrations and the dispatch guards used by their handlers.
# A handler using a new dispatch convention fails until the check understands it.
handlers = source.scan(/^func \((?:h \*Handler|s \*Server)\) (\w+)\([^\n]*?\{([\s\S]*?)(?=\nfunc |\z)/).to_h
registered = source.scan(/mux\.HandleFunc\("\/api\/v1(\/[^"\n]+)", h\.(\w+)\)/) +
  source.scan(/mux\.Handle\("\/api\/v1(\/[^"\n]+)", RequestIDMiddleware\(http\.HandlerFunc\(platform\.(\w+)\)\)\)/)
expected = registered.flat_map do |path, handler|
  body = handlers.fetch(handler)
  methods = body.scan(/case\s+http\.Method(\w+)|r\.Method\s*(?:==|!=)\s*http\.Method(\w+)|h\.method\(w, r, http\.Method(\w+)/).flatten.compact
  if methods.empty? && (delegated = body.match(/\A\s*h\.(\w+)\(w, r\)\s*\}/))
    methods = handlers.fetch(delegated[1]).scan(/h\.method\(w, r, http\.Method(\w+)\)/).flatten
  end
  abort "Cannot determine methods for #{path} (#{handler})" if methods.empty?
  methods.uniq.map { |method| [path, method.downcase] }
end

def resolve_reference(contract, reference)
  reference.delete_prefix('#/').split('/').reduce(contract) { |object, part| object.fetch(part) }
end

http_methods = %w[get put post delete options head patch trace]
actual = contract.fetch('paths').flat_map do |path, definition|
  definition.map do |method, operation|
    next unless http_methods.include?(method)

    parameters = (definition.fetch('parameters', []) + operation.fetch('parameters', [])).map do |parameter|
      parameter.key?('$ref') ? resolve_reference(contract, parameter.fetch('$ref')) : parameter
    end
    path_parameters = parameters.select { |parameter| parameter['in'] == 'path' && parameter['required'] == true }
    unless path_parameters.map { |parameter| parameter['name'] }.sort == path.scan(/\{([^}]+)\}/).flatten.sort
      abort "Missing required path parameter for #{method.upcase} #{path}"
    end
    abort "Missing responses for #{method.upcase} #{path}" if operation.fetch('responses').empty?
    [path, method]
  end.compact
end

def check_references(node, contract)
  case node
  when Hash
    node.each do |key, value|
      if key == '$ref' && value.start_with?('#/')
        resolved = resolve_reference(contract, value)
        abort "Empty OpenAPI reference #{value}" unless resolved
      else
        check_references(value, contract)
      end
    end
  when Array
    node.each { |value| check_references(value, contract) }
  end
end

check_references(contract, contract)
missing = expected - actual
extra = actual - expected
abort "Missing operations: #{missing.inspect}\nExtra operations: #{extra.inspect}" unless missing.empty? && extra.empty?

puts "OpenAPI documents #{actual.size} registered operations."
