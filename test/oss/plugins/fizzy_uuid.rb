# Fizzy stores uuid columns as binary(16) on MySQL, with an adapter
# extension of its own (config/initializers/uuid_primary_keys.rb).
exit 1 unless ARGV == %w[type uuid] && ENV["MUNAGI_ADAPTER"] == "mysql"

puts "binary(16)"
