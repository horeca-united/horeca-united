-- Extra nabootsing voor de systeemstatus-tests: storage.buckets, pg_cron en pg_net (lokaal, geen productiedata).
create table if not exists storage.buckets (id text primary key, name text, public boolean default false);
insert into storage.buckets values ('huos-pilot-private','huos-pilot-private',false) on conflict do nothing;
create schema if not exists cron; create schema if not exists net;
create table if not exists cron.job (jobid bigserial primary key, jobname text, active boolean default true);
create table if not exists cron.job_run_details (runid bigserial primary key, jobid bigint, status text, start_time timestamptz default now());
create table if not exists net._http_response (id bigserial primary key, status_code int, timed_out boolean default false, created timestamptz default now());
