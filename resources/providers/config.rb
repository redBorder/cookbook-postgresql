# Cookbook:: postgresql
# Provider:: config

include Postgresql::Helper

action :add do
  begin
    user = new_resource.user
    routes = local_routes
    sync_pending = '/var/lib/pgsql/data/rb_sync_pending'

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

    # before initdb: a joining node needs rep's password to sync
    openbao_secret_file 'postgresql-rep' do
      source 'pgpass.ctmpl.erb'
      cookbook 'postgresql'
      destination Postgresql::Helper::REP_PGPASS
      selinux_type 'postgresql_var_run_t' # postgres (postgresql_t) cannot read var_run_t: replica sends no password
      owner user
      group user
      mode '0600'
    end

    link '/var/lib/pgsql/.pgpass' do
      to Postgresql::Helper::REP_PGPASS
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

      file sync_pending do
        only_if { (m = find_master_ip) && !`hostname -I`.split.include?(m) }
      end
    end

    # rb_sync_from_master.sh replaces the data directory, marker included
    ruby_block 'sync_if_not_master' do
      block { sync_from_master(find_master_ip) }
      only_if { ::File.exist?(sync_pending) && find_master_ip }
    end

    vip = (data_bag_item('rBglobal', 'ipvirtual-internal-postgresql')['ip'] rescue nil)
    template '/var/lib/pgsql/data/pg_hba.conf' do
      source 'pg_hba.conf.erb'
      owner user
      group user
      mode '0644'
      cookbook 'postgresql'
      variables(routes: routes, method: hba_password_method,
                local_ips: ([new_resource.ipaddress, vip].compact.uniq - ['127.0.0.1']) & `hostname -I`.split)
      notifies :reload, 'service[postgresql]'
    end

    service 'postgresql' do
      service_name 'postgresql'
      ignore_failure true
      supports status: true, reload: true, restart: true, enable: true
      action [:start, :enable]
    end

    # primary only: replicas get it through WAL
    ruby_block 'Set the PostgreSQL password of rep' do
      block { set_rep_password(rep_password) }
      sensitive true
      ignore_failure true
      only_if { rep_password && (v = rep_verifier_on_primary) && !scram_matches?(v, rep_password) }
    end

    # postgresql.conf is only written at initdb
    psql = Postgresql::Helper::PSQL
    execute 'Store new PostgreSQL passwords as SCRAM-SHA-256' do
      command "#{psql} -c \"ALTER SYSTEM SET password_encryption = 'scram-sha-256'\" -c 'SELECT pg_reload_conf()'"
      only_if "#{psql} -c 'SELECT 1'"
      not_if "#{psql} -c 'SHOW password_encryption' | grep -qx scram-sha-256"
    end

    openbao_secret_file 'postgresql-db-redborder' do
      source 'db_redborder_pass.ctmpl.erb'
      cookbook 'postgresql'
      destination '/run/rb-secrets/postgresql/db_redborder_pass'
      owner 'root'
      group 'root'
      mode '0600'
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
