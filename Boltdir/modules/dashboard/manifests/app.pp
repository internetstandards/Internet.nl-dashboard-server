# dashboard app, queue and database
class dashboard::app (
  $secret_key,
  $field_encryption_key,
  $image_tag = latest,
  $sentry_dsn = undef,
  $wsm_internet_nl_api_url = undef,
  $auto_update_interval = undef,
  $_hosts = $dashboard::hosts << "${dashboard::subdomain}.${dashboard::domain}",
  $hosts = join($_hosts,'|'),
  $hostrules = "(${join(prefix(suffix($_hosts, '")'),'Host("'), " || ")})",
) {
  include ::dashboard::ctlssa

  $wsm_internet_nl_api_url_env = $wsm_internet_nl_api_url ? {
    undef   => [],
    default => ["WSM_INTERNET_NL_API_URL=${wsm_internet_nl_api_url}"],
  }

  file { '/usr/local/bin/dashboard':
    source => 'puppet:///modules/dashboard/dashboard.sh',
    mode   => '0755',
  }
  -> ::Docker::Run['dashboard']

  ::docker::run { 'dashboard-static':
    image                 => "ghcr.io/internetstandards/dashboard-static:${image_tag}",
    systemd_restart       => always,
    net                   => dashboard,
    health_check_interval => 60,
    volumes               => [
      '/srv/dashboard-frontend/uploads/:/source/dashboard/uploads',
    ],
    labels                => [
      'traefik.enable=true',
      "traefik.http.routers.dashboard-static.rule=${hostrules}",
      'traefik.http.routers.dashboard-static.entrypoints=websecure',
    ],
  }

  # all paths that should be routed to Django dynamic backend
  $dynamic_content_paths = join([
    # Fix https://github.com/internetstandards/Internet.nl-dashboard/issues/653: prevent confusion between django path and app path by anchoring app paths with ^.
    '^/admin/',
    '^/api/',
    '^/data/',
    '^/jet/',
    '^/logout$',
    '^/mail/',
    '^/session/',
    '^/static/',
    '^/upload/',
    '^/security\\.txt$',
    '^/\\.well-known/security\\.txt$'
  ], '|')

  ::docker::run { 'dashboard':
    image                 => "ghcr.io/internetstandards/dashboard:${image_tag}",
    extra_parameters      => ['--security-opt seccomp=unconfined'],
    systemd_restart       => always,
    net                   => dashboard,
    health_check_interval => 60,
    volumes               => [
      '/srv/dashboard-frontend/uploads/:/source/dashboard/uploads',
    ],
    labels                => [
      'traefik.enable=true',
      # all dynamic content should be served by Django, otherwise fallback to static content
      "traefik.http.routers.dashboard.rule=${hostrules} && PathRegexp(`${dynamic_content_paths}`)",
      'traefik.http.routers.dashboard.entrypoints=websecure',
    ],
    env                   => [
      "SECRET_KEY=${secret_key}",
      "FIELD_ENCRYPTION_KEY=${field_encryption_key}",
      'ALLOWED_HOSTS=*',
      'UWSGI_HARAKIRI=3600',
      'DJANGO_DATABASE=production',
      'DB_ENGINE=postgresql_psycopg2',
      'DB_HOST=db',
      'WORKER_ROLE=default',
      'BROKER=redis://broker:6379/0',
      'DRAMATIQ_BROKER_URL=redis://broker:6379/1',
      'DRAMATIQ_BROKER_URL_RESULT_BACKEND=redis://broker:6379/2',
      'DRAMATIQ_BROKER_URL_RATE_LIMITER_BACKEND=redis://broker:6379/3',
      "SENTRY_DSN=${sentry_dsn}",
      "DASHBOARD_SUBDOMAIN_SUGGESTION_SERVER_ADDRESS=https://${dashboard::subdomain}.${dashboard::domain}/ctlssa",
      "WSM_NAMESERVERS=${dashboard::dns_ip}",
      # reduce amount of concurrent worker processes
      'UWSGI_CHEAPER=1',
      'UWSGI_WORKERS=4',
    ] + $wsm_internet_nl_api_url_env,
    dns => [
        # use permissive resolver container (see `resolver` below)
        $dashboard::dns_ip
    ],
    # set memory limit to prevent container starving the OS of memory
    memory_limit => '4g',
  }
  ~> exec { 'migrate-db':
    command     => '/bin/systemctl start dashboard-migrate',
    refreshonly => true,
    # might fail if started to early after container start due to container having to be downloaded and started
    tries       => 60,
    try_sleep   => 5,
    timeout     => 600,
  }

  [
    ::Docker::Run[broker],
    ::Docker::Run[db],
  ] -> Exec['migrate-db']

  ::docker::run { 'dashboard-worker':
    image                 => "ghcr.io/internetstandards/dashboard:${image_tag}",
    extra_parameters      => ['--security-opt seccomp=unconfined'],
    systemd_restart       => always,
    net                   => dashboard,
    health_check_interval => 60,
    volumes               => [
      '/srv/dashboard-frontend/uploads/:/source/dashboard/uploads',
    ],
    env                   => [
      "SECRET_KEY=${secret_key}",
      "FIELD_ENCRYPTION_KEY=${field_encryption_key}",
      'ALLOWED_HOSTS=*',
      'DJANGO_DATABASE=production',
      'DB_ENGINE=postgresql_psycopg2',
      'DB_HOST=db',
      'WORKER_ROLE=default_ipv4',
      'BROKER=redis://broker:6379/0',
      'DRAMATIQ_BROKER_URL=redis://broker:6379/1',
      'DRAMATIQ_BROKER_URL_RESULT_BACKEND=redis://broker:6379/2',
      'DRAMATIQ_BROKER_URL_RATE_LIMITER_BACKEND=redis://broker:6379/3',
      "WSM_NAMESERVERS=${dashboard::dns_ip}",
      'C_FORCE_ROOT=1',
      "SENTRY_DSN=${sentry_dsn}",
    ] + $wsm_internet_nl_api_url_env,
    # for some reason redis tells us that kickoff3 exists, might be a glitch and that it's just kickoff...
    command               => 'celery_dashboard worker -Q storage,celery,isolated,kickoff,kickoff1,kickoff2,kickoff3,kickoff4,database_deprecate,database_deprecate3,database,database3',
    dns => [
        # use permissive resolver container (see `resolver` below)
        $dashboard::dns_ip
    ],
}

  ::docker::run { 'dashboard-worker-dramatiq-dns':
    image                 => "ghcr.io/internetstandards/dashboard:${image_tag}",
    extra_parameters      => ['--security-opt seccomp=unconfined'],
    systemd_restart       => always,
    net                   => dashboard,
    health_check_interval => 60,
    volumes               => [
      '/srv/dashboard-frontend/uploads/:/source/dashboard/uploads',
    ],
    env                   => [
      "SECRET_KEY=${secret_key}",
      "FIELD_ENCRYPTION_KEY=${field_encryption_key}",
      'ALLOWED_HOSTS=*',
      'DJANGO_DATABASE=production',
      'DB_ENGINE=postgresql_psycopg2',
      'DB_HOST=db',
      'DRAMATIQ_BROKER_URL=redis://broker:6379/1',
      'DRAMATIQ_BROKER_URL_RESULT_BACKEND=redis://broker:6379/2',
      'DRAMATIQ_BROKER_URL_RATE_LIMITER_BACKEND=redis://broker:6379/3',
      "WSM_NAMESERVERS=${dashboard::dns_ip}",
      "SENTRY_DSN=${sentry_dsn}",
    ] + $wsm_internet_nl_api_url_env,
    # django-dramatiq defaults to one process per available CPU and 8 threads per process.
    command               => 'rundramatiq --processes 1 --threads 16 --queues dns',
    dns => [
        # use permissive resolver container (see `resolver` below)
        $dashboard::dns_ip
    ],
  }

  ::docker::run { 'dashboard-worker-dramatiq-storage':
    image                 => "ghcr.io/internetstandards/dashboard:${image_tag}",
    extra_parameters      => ['--security-opt seccomp=unconfined'],
    systemd_restart       => always,
    net                   => dashboard,
    health_check_interval => 60,
    volumes               => [
      '/srv/dashboard-frontend/uploads/:/source/dashboard/uploads',
    ],
    env                   => [
      "SECRET_KEY=${secret_key}",
      "FIELD_ENCRYPTION_KEY=${field_encryption_key}",
      'ALLOWED_HOSTS=*',
      'DJANGO_DATABASE=production',
      'DB_ENGINE=postgresql_psycopg2',
      'DB_HOST=db',
      'DRAMATIQ_BROKER_URL=redis://broker:6379/1',
      'DRAMATIQ_BROKER_URL_RESULT_BACKEND=redis://broker:6379/2',
      'DRAMATIQ_BROKER_URL_RATE_LIMITER_BACKEND=redis://broker:6379/3',
      "WSM_NAMESERVERS=${dashboard::dns_ip}",
      "SENTRY_DSN=${sentry_dsn}",
    ] + $wsm_internet_nl_api_url_env,
    # django-dramatiq defaults to one process per available CPU and 8 threads per process.
    command               => 'rundramatiq --processes 1 --threads 8 --queues storage',
    dns => [
        # use permissive resolver container (see `resolver` below)
        $dashboard::dns_ip
    ],
  }

  ::docker::run { 'dashboard-worker-reporting':
    image                 => "ghcr.io/internetstandards/dashboard:${image_tag}",
    extra_parameters      => ['--security-opt seccomp=unconfined'],
    systemd_restart       => always,
    net                   => dashboard,
    health_check_interval => 60,
    volumes               => [
      '/srv/dashboard-frontend/uploads/:/source/dashboard/uploads',
    ],
    env                   => [
      "SECRET_KEY=${secret_key}",
      "FIELD_ENCRYPTION_KEY=${field_encryption_key}",
      'ALLOWED_HOSTS=*',
      'DJANGO_DATABASE=production',
      'DB_ENGINE=postgresql_psycopg2',
      'DB_HOST=db',
      'WORKER_ROLE=reporting',
      'BROKER=redis://broker:6379/0',
      'DRAMATIQ_BROKER_URL=redis://broker:6379/1',
      'DRAMATIQ_BROKER_URL_RESULT_BACKEND=redis://broker:6379/2',
      'DRAMATIQ_BROKER_URL_RATE_LIMITER_BACKEND=redis://broker:6379/3',
      "WSM_NAMESERVERS=${dashboard::dns_ip}",
      'C_FORCE_ROOT=1',
      "SENTRY_DSN=${sentry_dsn}",
    ] + $wsm_internet_nl_api_url_env,
    command               => 'celery_dashboard worker -Q reporting',
    dns => [
        # use permissive resolver container (see `resolver` below)
        $dashboard::dns_ip
    ],
}

  ::docker::run { 'dashboard-worker-scanning':
    image                 => "ghcr.io/internetstandards/dashboard:${image_tag}",
    extra_parameters      => ['--security-opt seccomp=unconfined'],
    systemd_restart       => always,
    net                   => dashboard,
    health_check_interval => 60,
    volumes               => [
      '/srv/dashboard-frontend/uploads/:/source/dashboard/uploads',
    ],
    env                   => [
      "SECRET_KEY=${secret_key}",
      "FIELD_ENCRYPTION_KEY=${field_encryption_key}",
      'ALLOWED_HOSTS=*',
      'DJANGO_DATABASE=production',
      'DB_ENGINE=postgresql_psycopg2',
      'DB_HOST=db',
      'WORKER_ROLE=default_ipv4',
      'BROKER=redis://broker:6379/0',
      'DRAMATIQ_BROKER_URL=redis://broker:6379/1',
      'DRAMATIQ_BROKER_URL_RESULT_BACKEND=redis://broker:6379/2',
      'DRAMATIQ_BROKER_URL_RATE_LIMITER_BACKEND=redis://broker:6379/3',
      "WSM_NAMESERVERS=${dashboard::dns_ip}",
      'C_FORCE_ROOT=1',
      "SENTRY_DSN=${sentry_dsn}",
    ] + $wsm_internet_nl_api_url_env,
    command               => 'celery_dashboard worker -Q ipv4,internet,internetnl',
    dns => [
        # use permissive resolver container (see `resolver` below)
        $dashboard::dns_ip
    ],
  }

  ::docker::run { 'dashboard-scheduler':
    image                 => "ghcr.io/internetstandards/dashboard:${image_tag}",
    extra_parameters      => ['--security-opt seccomp=unconfined'],
    systemd_restart       => always,
    net                   => dashboard,
    health_check_interval => 60,
    env                   => [
      "SECRET_KEY=${secret_key}",
      "FIELD_ENCRYPTION_KEY=${field_encryption_key}",
      'ALLOWED_HOSTS=*',
      'DJANGO_DATABASE=production',
      'DB_ENGINE=postgresql_psycopg2',
      'DB_HOST=db',
      'WORKER_ROLE=storage',
      'BROKER=redis://broker:6379/0',
      'DRAMATIQ_BROKER_URL=redis://broker:6379/1',
      'DRAMATIQ_BROKER_URL_RESULT_BACKEND=redis://broker:6379/2',
      'DRAMATIQ_BROKER_URL_RATE_LIMITER_BACKEND=redis://broker:6379/3',
      "WSM_NAMESERVERS=${dashboard::dns_ip}",
      'C_FORCE_ROOT=1',
      "SENTRY_DSN=${sentry_dsn}",
    ] + $wsm_internet_nl_api_url_env,
    command               => 'celery_dashboard beat -l info --pidfile=/var/tmp/celerybeat.pid',
    dns => [
        # use permissive resolver container (see `resolver` below)
        $dashboard::dns_ip
    ],
  }

  ::docker::run { 'db':
    image                 => 'postgres:18-alpine',
    systemd_restart       => always,
    volumes               => [
      '/srv/dashboard/db/:/var/lib/postgresql/',
    ],
    ports                 => [],
    net                   => dashboard,
    health_check_interval => 60,
    env                   => [
      'POSTGRES_DB=dashboard',
      'POSTGRES_USER=dashboard',
      'POSTGRES_PASSWORD=dashboard',
      "SENTRY_DSN=${sentry_dsn}",
    ],
    links                 => [
      'db:db',
      'broker:broker',
    ],
    # allow graceful shutdown of database
    stop_wait_time        => 60,
  }

  # reduce disk IO load during autovacuum on big tables
  # https://github.com/internetstandards/Internet.nl-dashboard/issues/703
  $psql = '/usr/bin/docker exec --env LC_ALL=C db psql --no-psqlrc --username=dashboard --dbname=dashboard --set=ON_ERROR_STOP=1'
  $vacuum_options = ['autovacuum_vacuum_cost_limit=100', 'autovacuum_vacuum_cost_delay=20']
  $tables = ['scanners_endpointgenericscan', 'reporting_urlreport']

  $checks = $vacuum_options.map |$option| {
    "/usr/bin/grep --extended-regexp '^Options: (.*, )?${option}(,|$)'"
  }

  $tables.each |$table| {
    exec { "configure autovacuum for ${table}":
      provider => shell,
      command  => "${psql} --command=\"ALTER TABLE public.${table} SET (${join($vacuum_options, ', ')})\"",
      unless   => "${psql} --command='\\d+ public.${table}' | ${join($checks, ' | ')}",
      require  => Exec['migrate-db'],
    }
  }

  ::docker::run { 'broker':
    image                 => 'redis:7.2.17-bookworm',
    systemd_restart       => always,
    net                   => dashboard,
    health_check_interval => 60,
  }

  # cleanup
  ::docker::run { ['worker', 'scheduler', 'dashboard-worker-dramatiq']:
    ensure           => absent,
    image            => "ghcr.io/internetstandards/dashboard:${image_tag}",
    extra_parameters => ['--security-opt seccomp=unconfined'],
  }

  # scripts and services for application update and db migration
  # by calling update and migration via systemd we automatically
  # get logging to journald and are sure we don't run 2 processes
  # at the same time
  systemd_file::service { 'dashboard-migrate':
    description => 'Run database migrations for dashboard application',
    type        => 'oneshot',
    # override default 'multi-user.target' so this is not started at boot
    wantedby    => [],
    execstart   => '/usr/local/bin/dashboard migrate',
  }
  -> service {'dashboard-migrate':
    enable => true,
  }
  -> file { '/usr/local/bin/dashboard-update':
    content => epp('dashboard/dashboard-update.sh', {
      image_tag=>$image_tag
    }),
    mode    => '0755',
  }
  -> systemd_file::service { 'dashboard-update':
    description => 'Update dashboard application',
    type        => 'oneshot',
    # override default 'multi-user.target' so this is not started at boot
    wantedby    => [],
    execstart   => '/usr/local/bin/dashboard-update',
  }
  -> service {'dashboard-update':
    enable => true,
  }

  file { '/usr/local/bin/dashboard-frontend-update':
    content => epp('dashboard/dashboard-frontend-update.sh', {
      image_tag=>$image_tag
    }),
    mode    => '0755',
  }
  -> systemd_file::service { 'dashboard-frontend-update':
    description => 'Update dashboard frontend container',
    type        => 'oneshot',
    # override default 'multi-user.target' so this is not started at boot
    wantedby    => [],
    execstart   => '/usr/local/bin/dashboard-frontend-update',
  }
  -> service {'dashboard-frontend-update':
    enable => true,
  }

  if $auto_update_interval {
    systemd_file::timer { 'dashboard-update':
      on_boot_sec          => $auto_update_interval,
      on_unit_inactive_sec => $auto_update_interval,
    }
    ~> exec { 'initial trigger dashboard-update timer':
      command     => '/bin/systemctl start dashboard-update.timer',
      refreshonly => true,
    }
  }


  file {
  '/etc/unbound':
    ensure => directory;

  '/etc/unbound/unbound.conf':
    content => epp('dashboard/unbound-permissive.conf', {});
  } ~>
  ::docker::run { 'resolver':
    # Alpine unbound 1.25.2-r2 with the CVE-2026-81642 fix
    # `docker buildx imagetools inspect alpinelinux/unbound:latest | grep Digest`
    image                 => 'alpinelinux/unbound@sha256:a9a03a985d8ccd1a8fda5d94397f22fca3adee380c47e49374137093f55a4ce4',
    systemd_restart       => always,
    net                   => dashboard,
    health_check_interval => 60,
    env                   => [
    ],
    extra_parameters => ["--ip=${dashboard::dns_ip}"],
    volumes => [
        "/etc/unbound/unbound.conf:/etc/unbound/unbound.conf",
    ],
    health_check_cmd => "/usr/sbin/unbound-control -c /etc/unbound/unbound.conf status",
  }
}
