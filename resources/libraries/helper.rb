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
      $?.success? && out == '0' ? 'scram-sha-256' : 'md5'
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
