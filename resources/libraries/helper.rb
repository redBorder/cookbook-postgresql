require 'English'
require 'openssl'

module Postgresql
  module Helper
    def local_routes
      routes = []

      # Ejecuta el comando `ip route` y captura su salida
      ip_route_output = `ip route`
      ip_route_output.each_line do |line|
        next unless line.include?('link')
        # Obtiene el prefijo (por ejemplo, '192.168.1.0/24')
        prefix = line.split[0]
        routes.push(prefix) unless routes.include?(prefix)
      end
      routes
    end

    PSQL = '/bin/psql -h 127.0.0.1 -U postgres -d postgres -XAtq'.freeze

    # md5 until no role has an md5 verifier: md5 also accepts SCRAM verifiers
    def hba_password_method
      out = `#{PSQL} -c "SELECT count(*) FROM pg_authid WHERE rolpassword LIKE 'md5%'" 2>/dev/null`.strip
      $CHILD_STATUS.success? && out == '0' ? 'scram-sha-256' : 'md5'
    end

    # built here so the plain password never reaches the server log
    def scram_verifier(pass, salt = OpenSSL::Random.random_bytes(16), iterations = 4096)
      salted = OpenSSL::KDF.pbkdf2_hmac(pass, salt: salt, iterations: iterations, length: 32, hash: 'sha256')
      client = OpenSSL::HMAC.digest('sha256', salted, 'Client Key')
      server = OpenSSL::HMAC.digest('sha256', salted, 'Server Key')
      b = ->(s) { [s].pack('m0') }
      "SCRAM-SHA-256$#{iterations}:#{b.call(salt)}$#{b.call(OpenSSL::Digest::SHA256.digest(client))}:#{b.call(server)}"
    end

    def scram_matches?(verifier, pass)
      m = /\ASCRAM-SHA-256\$(\d+):([^$]+)\$/.match(verifier) or return false
      scram_verifier(pass, m[2].unpack1('m'), m[1].to_i) == verifier
    end

    REP_PGPASS = '/run/rb-secrets/postgresql-rep/pgpass'.freeze

    # rep's password from the agent-rendered pgpass; nil until the agent has written it
    def rep_password
      pass = ::File.read(REP_PGPASS).strip.split(':', 5).last.to_s
      pass.empty? || pass == '<no value>' ? nil : pass
    rescue Errno::ENOENT
      nil
    end

    # a joining replica: wait for the agent (its delayed restart comes too late), then copy the primary
    def sync_from_master(master_ip)
      unless rep_password
        system('systemctl restart openbao-agent')
        30.times { rep_password ? break : sleep(1) }
      end
      if !rep_password
        Chef::Log.warn('PostgreSQL sync postponed: no rep password in pgpass yet')
      elsif !system("rb_sync_from_master.sh #{master_ip}")
        Chef::Log.error('rb_sync_from_master.sh failed, retrying on the next run')
      end
    end

    # SCRAM verifier stored on the primary for rep: nil on a replica or without a server
    def rep_verifier_on_primary
      out = `#{PSQL} -c "SELECT 'x' || coalesce(rolpassword, '') FROM pg_authid WHERE rolname = 'rep' AND NOT pg_is_in_recovery()" 2>/dev/null`
      $CHILD_STATUS.success? && out.start_with?('x') ? out.strip[1..-1] : nil
    end

    def set_rep_password(pass)
      cmd = Mixlib::ShellOut.new("#{PSQL} -v ON_ERROR_STOP=1", input: "ALTER ROLE rep PASSWORD '#{scram_verifier(pass)}';\n").run_command
      # no output in the message: psql echoes the statement
      raise "ALTER ROLE rep failed (exit #{cmd.exitstatus})" if cmd.error?
    end

    def find_master_ip
      cluster_info = node.dig('redborder', 'cluster_info')
      postgresql_managers = node.dig('redborder', 'managers_per_services', 'postgresql')

      if cluster_info && postgresql_managers
        postgres_ips = cluster_info.select { |m, _| postgresql_managers.include?(m) }.map { |_, v| v['ipaddress_sync'] }
        postgres_ips.first
      end
    end
  end
end
