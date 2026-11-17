# Cookbook:: postgresql
# Provider:: config

include Postgresql::Helper

action :add do
  begin
    user = new_resource.user
    routes = local_routes
    openbao = new_resource.openbao
    pgpass = '/run/rb-secrets/postgresql-rep/pgpass'

    dnf_package 'postgresql' do
      action :upgrade
    end

    dnf_package 'postgresql-server' do
      action :upgrade
    end

    execute 'create_user' do
      command '/usr/sbin/useradd -r postgres'
      ignore_failure true
      not_if 'getent passwd postgres'
    end

    # Password of the replication user rep: libpq (pg_basebackup, the walreceiver, rb_check_postgresql.sh)
    # reads ~postgres/.pgpass, a link to the agent's file in /run. Before initdb: a joining node needs it to sync.
    openbao_secret_file 'postgresql-rep' do
      source 'pgpass.ctmpl.erb'
      cookbook 'postgresql'
      destination pgpass
      owner user
      group user
      mode '0600'
      action openbao ? :add : :remove
    end

    link '/var/lib/pgsql/.pgpass' do
      to pgpass
      action openbao ? :create : :delete
      only_if { openbao || ::File.symlink?('/var/lib/pgsql/.pgpass') }
    end

    unless ::File.exist? '/var/lib/pgsql/data/postgresql.conf'
      Chef::Log.info('Initializing postgresql service')
      execute 'postgresql_initdb' do
        user user
        command 'initdb -D /var/lib/pgsql/data'
        action :run
      end

      template '/var/lib/pgsql/data/postgresql.conf' do
        source 'postgresql.conf.erb'
        owner user
        group user
        mode '0644'
        cookbook 'postgresql'
        notifies :restart, 'service[postgresql]'
      end

      ruby_block 'sync_if_not_master' do
        block do
          master_ip = find_master_ip
          if master_ip
            local_ips = `hostname -I`.split
            unless local_ips.include?(master_ip)
              # The agent restart for pgpass is delayed to the end of the run: the sync needs it now
              if openbao && !::File.size?(pgpass)
                system('systemctl restart openbao-agent')
                30.times { ::File.size?(pgpass) ? break : sleep(1) }
              end
              system("rb_sync_from_master.sh #{master_ip}")
            end
          end
        end
        action :run
      end
    end

    # rep was created without a password (rb_configure_leader.sh): give it the one in OpenBao, on the
    # primary only (replicas get it through WAL). Later changes come from 'rb_openbao rotate db_rep'.
    ruby_block 'Set the PostgreSQL password of rep' do
      block do
        pass = ::File.read(pgpass).strip.split(':', 5).last
        cmd = Mixlib::ShellOut.new("#{Postgresql::Helper::PSQL} -v ON_ERROR_STOP=1",
                                   input: "ALTER ROLE rep PASSWORD '#{scram_verifier(pass)}';\n").run_command
        # no stdout/stderr in the message: psql echoes the failing statement
        raise "ALTER ROLE rep failed (exit #{cmd.exitstatus})" if cmd.error?
      end
      sensitive true
      ignore_failure true
      only_if do
        openbao && ::File.size?(pgpass) &&
          `#{Postgresql::Helper::PSQL} -c "SELECT pg_is_in_recovery() = false AND rolpassword IS NULL FROM pg_authid WHERE rolname = 'rep'" 2>/dev/null`.strip == 't'
      end
    end

    vip = (data_bag_item('rBglobal', 'ipvirtual-internal-postgresql')['ip'] rescue nil)
    template '/var/lib/pgsql/data/pg_hba.conf' do
      source 'pg_hba.conf.erb'
      owner user
      group user
      mode '0644'
      cookbook 'postgresql'
      variables(routes: routes, user: user, openbao: openbao, method: (hba_password_method if openbao),
                local_ips: [new_resource.ipaddress, vip].compact.uniq - ['127.0.0.1'])
      notifies :reload, 'service[postgresql]' # pg_hba.conf needs no restart
    end

    service 'postgresql' do
      service_name 'postgresql'
      ignore_failure true
      supports status: true, reload: true, restart: true, enable: true
      action [:start, :enable]
    end

    # Existing databases (postgresql.conf is only written at initdb): new passwords as SCRAM-SHA-256, not md5.
    # Roles keep their old md5 verifier until their password is set again ('rb_openbao rotate').
    psql = 'psql -h 127.0.0.1 -U postgres -XAt'
    execute 'Store new PostgreSQL passwords as SCRAM-SHA-256' do
      command "#{psql} -c \"ALTER SYSTEM SET password_encryption = 'scram-sha-256'\" && #{psql} -c 'SELECT pg_reload_conf()'"
      only_if "#{psql} -c 'SELECT 1'"
      not_if "#{psql} -c 'SHOW password_encryption' | grep -qx scram-sha-256"
    end

    # rb_ingest_vuln_cve_pg.rb (root) reads the redborder DB password from here, in memory only
    openbao_secret_file 'postgresql-db-redborder' do
      source 'db_redborder_pass.ctmpl.erb'
      cookbook 'postgresql'
      destination '/run/rb-secrets/postgresql/db_redborder_pass'
      owner 'root'
      group 'root'
      mode '0600'
      action new_resource.openbao ? :add : :remove
    end

    Chef::Log.info('PostgreSQL cookbook has been processed')
  rescue => e
    Chef::Log.error(e.message)
  end
end

action :remove do
  begin
    service 'postgresql' do
      service_name 'postgresql'
      ignore_failure true
      supports status: true, enable: true
      action [:stop, :disable]
    end

    dnf_package 'postgresql-server' do
      action :remove
    end

    directory '/var/lib/pgsql' do
      recursive true
      action :delete
      ignore_failure true
    end

    Chef::Log.info('PostgreSQL cookbook has been processed')
  rescue => e
    Chef::Log.error(e.message)
  end
end

action :register do
  begin
    ipaddress = new_resource.ipaddress

    unless node['postgresql']['registered']
      query = {}
      service_id = "postgresql-#{node['hostname']}"
      query['ID'] = service_id
      query['Name'] = 'postgresql'
      query['Address'] = ipaddress
      query['Port'] = 5432
      json_query = Chef::JSONCompat.to_json(query)

      execute 'Register service in consul' do
        command "curl -X PUT http://localhost:8500/v1/agent/service/register -d '#{json_query}' &>/dev/null"
        action :nothing
      end.run_action(:run)

      health_check_json = {
        'Name' => 'postgresql-health-check',
        'Args' => ['/usr/lib/redborder/bin/rb_check_postgresql.sh'],
        'Interval' => '60s',
        'Timeout' => '10s',
        'Notes' => 'Health check PostgreSQL replication',
        'ServiceID' => service_id,
      }.to_json

      execute 'Register PostgreSQL Consul Health Check' do
        command "curl -X PUT http://localhost:8500/v1/agent/check/register -d '#{health_check_json}' &>/dev/null"
        action :nothing
      end.run_action(:run)

      node.normal['postgresql']['registered'] = true
      Chef::Log.info('Postgresql service has been registered to consul')
    end
  rescue => e
    Chef::Log.error(e.message)
  end
end

action :deregister do
  begin
    if node['postgresql']['registered']
      execute 'Deregister service in consul' do
        command "curl -X PUT http://localhost:8500/v1/agent/service/deregister/postgresql-#{node['hostname']} &>/dev/null"
        action :nothing
      end.run_action(:run)

      node.normal['postgresql']['registered'] = false
      Chef::Log.info('Postgresql service has been deregistered from consul')
    end
  rescue => e
    Chef::Log.error(e.message)
  end
end
