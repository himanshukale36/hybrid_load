# frozen_string_literal: true

require "json"
require "net/http"
require "socket"
require "timeout"
require "uri"

app_root = File.expand_path(ENV.fetch("RAILS_APP_ROOT"))
port = Integer(ENV.fetch("PORT", "9299"))
uri = URI("http://127.0.0.1:#{port}/")
manifest = ENV["HYBRID_LOAD_MANIFEST"]
manifest = File.expand_path(manifest) if manifest
mode = ENV.fetch("HYBRID_LOAD_MODE", "hybrid_load")

environment = {
  "RAILS_ENV" => ENV.fetch("RAILS_ENV", "production"),
  "HYBRID_LOAD_MODE" => mode
}
environment["HYBRID_LOAD_MANIFEST"] = manifest if manifest

started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
begin
  probe = TCPSocket.new("127.0.0.1", port)
  probe.close
  raise "port #{port} is already in use"
rescue Errno::ECONNREFUSED
  nil
end

pid = Process.spawn(
  environment,
  RbConfig.ruby,
  "-I#{File.expand_path("../lib", __dir__)}",
  "-S",
  "puma",
  "-b",
  "tcp://127.0.0.1:#{port}",
  File.join(app_root, "config.ru"),
  chdir: app_root,
  out: File::NULL,
  err: File::NULL
)

begin
  Timeout.timeout(Integer(ENV.fetch("HYBRID_LOAD_PUMA_TIMEOUT", "60"))) do
    loop do
      if Process.waitpid(pid, Process::WNOHANG)
        raise "Puma exited before binding to port #{port}"
      end
      begin
        socket = TCPSocket.new("127.0.0.1", port)
        socket.close
        break
      rescue Errno::ECONNREFUSED, Errno::ECONNRESET
        sleep 0.01
      end
    end
  end
  raise "Puma process exited during startup" unless Process.kill(0, pid)
  ready = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  request_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  response = Net::HTTP.get_response(uri)
  request_seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - request_started
  raise "unexpected response: #{response.code}" unless response.code == "200"

  rss_bytes = begin
    status = File.read("/proc/#{pid}/status")
    status[/^VmRSS:\s+(\d+) kB$/, 1].to_i * 1024
  rescue StandardError
    0
  end

  puts JSON.generate(
    "mode" => mode,
    "boot_seconds" => ready - started,
    "first_request_seconds" => request_seconds,
    "rss_bytes" => rss_bytes
  )
ensure
  Process.kill("TERM", pid) rescue nil
  begin
    Timeout.timeout(10) { Process.wait(pid) }
  rescue Timeout::Error
    Process.kill("KILL", pid) rescue nil
    Process.wait(pid) rescue nil
  rescue Errno::ECHILD
    nil
  end
end
