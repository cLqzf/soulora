-- Additive migration for Soulora Research. Does not touch feedback/admin/Auth tables.
begin;
create table public.wellmeal_devices (
  id uuid primary key,
  credential_hash text not null check (credential_hash ~ '^[a-f0-9]{64}$'),
  created_at timestamptz not null default now(),
  revoked_at timestamptz
);
create table public.wellmeal_rate_buckets (
  key text not null,
  bucket_start bigint not null,
  requests integer not null default 1 check(requests > 0),
  expires_at timestamptz not null,
  primary key(key,bucket_start)
);
create index wellmeal_rate_expiry on public.wellmeal_rate_buckets(expires_at);
create table public.wellmeal_recognitions (
  device_id uuid not null references public.wellmeal_devices(id),
  id uuid not null,
  image_digest text not null check(image_digest ~ '^[a-f0-9]{64}$'),
  status text not null default 'processing' check(status in ('processing','succeeded','failed')),
  result jsonb,
  error_code text,
  created_at timestamptz not null default now(),
  primary key(device_id,id)
);
create index wellmeal_recognition_created on public.wellmeal_recognitions(created_at);
alter table public.wellmeal_devices enable row level security;
alter table public.wellmeal_rate_buckets enable row level security;
alter table public.wellmeal_recognitions enable row level security;
revoke all on public.wellmeal_devices,public.wellmeal_rate_buckets,public.wellmeal_recognitions from public,anon,authenticated;
grant select,insert,update,delete on public.wellmeal_devices,public.wellmeal_rate_buckets,public.wellmeal_recognitions to service_role;

create function public.wellmeal_take_quota(p_key text,p_limit integer,p_seconds integer)
returns boolean language plpgsql security invoker set search_path = '' as $$
declare used integer; bucket bigint;
begin
  if length(p_key) > 160 or p_limit not between 1 and 10000 or p_seconds not in (3600,86400) then raise exception 'invalid quota'; end if;
  bucket := floor(extract(epoch from now()) / p_seconds)::bigint;
  insert into public.wellmeal_rate_buckets as b(key,bucket_start,requests,expires_at)
    values(p_key,bucket,1,to_timestamp((bucket+1)*p_seconds)+interval '1 day')
    on conflict(key,bucket_start) do update set requests=b.requests+1
    returning requests into used;
  -- Bounded cleanup prevents unbounded quota metadata growth on the Free plan.
  delete from public.wellmeal_rate_buckets where (key,bucket_start) in
    (select key,bucket_start from public.wellmeal_rate_buckets where expires_at < now() limit 100);
  return used <= p_limit;
end $$;
create function public.wellmeal_reserve_recognition(p_device uuid,p_id uuid,p_digest text)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare job public.wellmeal_recognitions;
begin
  -- Serializes registration/recognition reservations for this installation.
  perform 1 from public.wellmeal_devices where id=p_device and revoked_at is null for update;
  if not found then raise exception 'device unavailable'; end if;
  select * into job from public.wellmeal_recognitions where device_id=p_device and id=p_id;
  if found then
    if job.image_digest <> p_digest then return jsonb_build_object('state','conflict'); end if;
    return jsonb_build_object('state',job.status,'result',job.result);
  end if;
  if exists(select 1 from public.wellmeal_recognitions where device_id=p_device and status='processing' and created_at > now()-interval '90 seconds') then
    return jsonb_build_object('state','processing');
  end if;
  insert into public.wellmeal_recognitions(device_id,id,image_digest) values(p_device,p_id,p_digest);
  return jsonb_build_object('state','new');
end $$;
create function public.wellmeal_finish_recognition(p_device uuid,p_id uuid,p_result jsonb,p_error text)
returns void language plpgsql security invoker set search_path = '' as $$
begin
  update public.wellmeal_recognitions set status=case when p_error is null then 'succeeded' else 'failed' end,
    result=p_result,error_code=p_error where device_id=p_device and id=p_id and status='processing';
end $$;
revoke all on function public.wellmeal_take_quota(text,integer,integer),public.wellmeal_reserve_recognition(uuid,uuid,text),public.wellmeal_finish_recognition(uuid,uuid,jsonb,text) from public,anon,authenticated;
grant execute on function public.wellmeal_take_quota(text,integer,integer),public.wellmeal_reserve_recognition(uuid,uuid,text),public.wellmeal_finish_recognition(uuid,uuid,jsonb,text) to service_role;
comment on table public.wellmeal_recognitions is 'No photos. Recognition result/operation receipts; configure retention after the retry window before deleting receipts.';
commit;
