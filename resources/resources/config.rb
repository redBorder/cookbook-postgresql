# Cookbook:: postgresql
# Resource:: config

actions :add, :remove, :register, :deregister
default_action :add

attribute :user, kind_of: String, default: 'postgres'
attribute :postgresql_port, kind_of: Integer, default: 5432
attribute :cdomain, kind_of: String, default: 'redborder.cluster'
attribute :ipaddress, kind_of: String, default: '127.0.0.1'
# true: service passwords live in OpenBao (agent files in /run), not in data bags
attribute :openbao, kind_of: [TrueClass, FalseClass], default: false
