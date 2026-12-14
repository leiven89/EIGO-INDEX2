-- 「死を見るな」みんなのランキング（ベスト更新制）
-- Supabase の SQL Editor に全部貼り付けて Run。何度実行しても大丈夫です。
--
-- しくみ
--  ・1人1行。初回に名前を登録すると、以後は自己ベストを出すたびにその行が自動で上書きされる
--  ・本人の確認は端末に保存した秘密の合言葉（トークン）で行う。DBにはそのハッシュしか残らない
--  ・テーブルには誰も直接書き込めない。読み書きは下の関数を通したときだけ
--  ・荒らし対策：他人の行は変えられない／削除できない／ありえない点数は拒否／
--    ゲーム開始から短すぎる記録は拒否／同じ回線からの新規登録は1日5人まで／連打は拒否

-- 旧ランキング（1プレイ1行）は scores_old に退避して非公開にする
do $$ begin
  if to_regclass('public.scores') is not null and to_regclass('public.scores_old') is null then
    alter table public.scores rename to scores_old;
  end if;
  if to_regclass('public.scores_old') is not null then
    revoke all on public.scores_old from anon, authenticated;
  end if;
end $$;

-- プレイヤー（1人1行）
create table if not exists public.players (
  id             uuid primary key default gen_random_uuid(),
  token_hash     bytea not null unique,
  name           text not null check (char_length(name) between 1 and 10),
  best           integer not null default 0,
  n              integer not null default 0,
  combo          integer not null default 0,
  cause          text,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now(),
  last_submit_at timestamptz not null default now()
);
create index if not exists players_best_idx on public.players (best desc, updated_at);
alter table public.players add column if not exists legacy boolean not null default false;

-- 旧ランキング（scores_old）の記録を新ランキングに戻す
--  ・同じ名前が何件もある場合は、その名前のいちばん高い記録だけを1行として戻す
--  ・戻した行は誰も合言葉を持っていないので、だれにも書き換えられない（固定の記録）
--  ・何度実行しても二重には戻さない
do $$ begin
  if to_regclass('public.scores_old') is not null then
    insert into public.players (token_hash, name, best, n, combo, cause, created_at, updated_at, last_submit_at, legacy)
    select sha256(convert_to('legacy:' || gen_random_uuid()::text || clock_timestamp()::text, 'UTF8')),
           s.name, s.score, coalesce(s.n, 0), coalesce(s.combo, 0), s.cause, s.created_at, s.created_at, s.created_at, true
      from (select distinct on (name) * from public.scores_old
             where score > 0 and char_length(name) between 1 and 10
             order by name, score desc, created_at) s
     where not exists (select 1 from public.players p where p.legacy and p.name = s.name);
  end if;
end $$;

-- 1回分のプレイ（開始時刻を記録して、短すぎる記録をはじく）
create table if not exists public.runs (
  id         uuid primary key default gen_random_uuid(),
  ip_hash    bytea,
  started_at timestamptz not null default now(),
  used       boolean not null default false
);
create index if not exists runs_ip_idx on public.runs (ip_hash, started_at);
create index if not exists runs_time_idx on public.runs (started_at);

-- 新規登録の記録（同じ回線からの大量登録を防ぐ）
create table if not exists public.signups (
  ip_hash bytea not null,
  at      timestamptz not null default now()
);
create index if not exists signups_ip_idx on public.signups (ip_hash, at);

-- どのテーブルも、外から直接は読めない・書けない
alter table public.players enable row level security;
alter table public.runs    enable row level security;
alter table public.signups enable row level security;
revoke all on public.players, public.runs, public.signups from anon, authenticated;

-- 接続元IPのハッシュ（IPそのものは保存しない）
create or replace function public._ip_hash() returns bytea
language sql stable set search_path = public as $$
  select sha256(convert_to(coalesce(
    nullif(current_setting('request.headers', true), '')::json ->> 'cf-connecting-ip',
    split_part(nullif(current_setting('request.headers', true), '')::json ->> 'x-forwarded-for', ',', 1),
    'unknown') || ':shi-reel', 'UTF8'))
$$;

-- ゲーム開始時に呼ぶ：プレイ番号を発行
create or replace function public.start_run() returns uuid
language plpgsql security definer set search_path = public as $$
declare ip bytea := _ip_hash(); rid uuid;
begin
  delete from runs where started_at < now() - interval '1 day';
  if (select count(*) from runs where ip_hash = ip and started_at > now() - interval '1 minute') >= 30 then
    raise exception 'too many runs';
  end if;
  insert into runs (ip_hash) values (ip) returning id into rid;
  return rid;
end $$;

-- 記録を送る：初回は登録、2回目以降はベストを更新したときだけ上書き
create or replace function public.submit_score(
  p_token text, p_run uuid, p_name text, p_score int, p_n int, p_combo int, p_cause text)
returns json
language plpgsql security definer set search_path = public as $$
declare
  h bytea; r runs%rowtype; pl players%rowtype; nm text;
  improved boolean := false; ip bytea := _ip_hash();
begin
  if p_token is null or char_length(p_token) not between 32 and 128 then raise exception 'bad token'; end if;
  h := sha256(convert_to(p_token, 'UTF8'));
  nm := btrim(regexp_replace(coalesce(p_name, ''), '[[:cntrl:]]', '', 'g'));
  if char_length(nm) not between 1 and 10 then raise exception 'bad name'; end if;
  if p_score is null or p_n is null or p_combo is null
     or p_score < 1 or p_score > 2000000 or p_n < 0 or p_n > 3000
     or p_combo < 0 or p_combo > p_n + 1 or p_score > (p_n + 1) * 1200 then
    raise exception 'implausible';
  end if;
  if char_length(coalesce(p_cause, '')) > 30 then raise exception 'bad cause'; end if;

  -- そのプレイが本当に始まっていて、十分な時間が経っているか
  select * into r from runs where id = p_run for update;
  if not found or r.used then raise exception 'bad run'; end if;
  if now() - r.started_at > interval '30 minutes' then raise exception 'run expired'; end if;
  if extract(epoch from now() - r.started_at) < p_n * 0.15 + 1 then raise exception 'too fast'; end if;
  update runs set used = true where id = p_run;

  select * into pl from players where token_hash = h for update;
  if not found then
    if (select count(*) from signups where ip_hash = ip and at > now() - interval '1 day') >= 5 then
      raise exception 'too many signups';
    end if;
    insert into signups (ip_hash) values (ip);
    insert into players (token_hash, name, best, n, combo, cause)
      values (h, nm, p_score, p_n, p_combo, p_cause) returning * into pl;
    improved := true;
  else
    if now() - pl.last_submit_at < interval '5 seconds' then raise exception 'slow down'; end if;
    if p_score > pl.best then
      update players set name = nm, best = p_score, n = p_n, combo = p_combo, cause = p_cause,
             updated_at = now(), last_submit_at = now()
       where id = pl.id returning * into pl;
      improved := true;
    else
      update players set last_submit_at = now() where id = pl.id returning * into pl;
    end if;
  end if;

  return json_build_object('id', pl.id, 'name', pl.name, 'best', pl.best, 'improved', improved,
    'rank', (select count(*) + 1 from players where best > pl.best));
end $$;

-- 名前の変更（本人のみ）
create or replace function public.rename_player(p_token text, p_name text) returns json
language plpgsql security definer set search_path = public as $$
declare h bytea; pl players%rowtype; nm text;
begin
  if p_token is null or char_length(p_token) not between 32 and 128 then raise exception 'bad token'; end if;
  h := sha256(convert_to(p_token, 'UTF8'));
  nm := btrim(regexp_replace(coalesce(p_name, ''), '[[:cntrl:]]', '', 'g'));
  if char_length(nm) not between 1 and 10 then raise exception 'bad name'; end if;
  select * into pl from players where token_hash = h for update;
  if not found then raise exception 'not registered'; end if;
  if now() - pl.last_submit_at < interval '5 seconds' then raise exception 'slow down'; end if;
  update players set name = nm, last_submit_at = now() where id = pl.id returning * into pl;
  return json_build_object('id', pl.id, 'name', pl.name, 'best', pl.best,
    'rank', (select count(*) + 1 from players where best > pl.best));
end $$;

-- ランキングの取得（トークンなどは返さない）
create or replace function public.get_ranking(p_limit int default 50)
returns table (id uuid, name text, best int, n int, combo int, cause text, updated_at timestamptz)
language sql stable security definer set search_path = public as $$
  select id, name, best, n, combo, cause, updated_at
    from players where best > 0
   order by best desc, updated_at asc
   limit least(greatest(coalesce(p_limit, 50), 1), 100)
$$;

-- 外から呼べるのはこの4つだけ
revoke all on function public._ip_hash() from public, anon, authenticated;
revoke all on function public.start_run() from public;
revoke all on function public.submit_score(text, uuid, text, int, int, int, text) from public;
revoke all on function public.rename_player(text, text) from public;
revoke all on function public.get_ranking(int) from public;
grant execute on function public.start_run() to anon, authenticated;
grant execute on function public.submit_score(text, uuid, text, int, int, int, text) to anon, authenticated;
grant execute on function public.rename_player(text, text) to anon, authenticated;
grant execute on function public.get_ranking(int) to anon, authenticated;
