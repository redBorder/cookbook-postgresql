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

    # Roles that log in over the sync network with a password (KV db_*). The chef-server roles connect from
    # this node's own addresses (trusted), so their old md5 verifiers do not matter here.
    NETWORK_ROLES = %w(redborder druid radius airflow rep).freeze
    PSQL = '/bin/psql -h 127.0.0.1 -U postgres -d postgres -XAtq'.freeze

    # scram-sha-256 once no network role has an md5 verifier left ('rb_openbao rotate' re-sets them).
    # Until then md5: it still checks the password (and uses SCRAM for roles that already have a SCRAM verifier).
    def hba_password_method
      out = `#{PSQL} -c "SELECT count(*) FROM pg_authid WHERE rolname IN ('#{NETWORK_ROLES.join("','")}') AND rolpassword LIKE 'md5%'" 2>/dev/null`.strip
      $?.success? && out == '0' ? 'scram-sha-256' : 'md5'
    end

    # SCRAM-SHA-256 verifier as PostgreSQL stores it (RFC 5802/7677, 4096 iterations): the plain password
    # never reaches the server, so it cannot end up in its log. Generated hex passwords: no SASLprep needed.
    def scram_verifier(pass, salt = OpenSSL::Random.random_bytes(16))
      salted = OpenSSL::KDF.pbkdf2_hmac(pass, salt: salt, iterations: 4096, length: 32, hash: 'sha256')
      client = OpenSSL::HMAC.digest('sha256', salted, 'Client Key')
      server = OpenSSL::HMAC.digest('sha256', salted, 'Server Key')
      b = ->(s) { [s].pack('m0') }
      "SCRAM-SHA-256$4096:#{b.call(salt)}$#{b.call(OpenSSL::Digest::SHA256.digest(client))}:#{b.call(server)}"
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
