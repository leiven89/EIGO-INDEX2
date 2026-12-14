-- 「死を見るな」みんなのランキング用テーブル
-- Supabase の SQL Editor に貼り付けて Run するだけで準備完了。

create table if not exists public.scores (
  id         bigint generated always as identity primary key,
  name       text not null check (char_length(name) between 1 and 10),
  score      integer not null check (score between 1 and 2000000),
  n          integer not null default 0 check (n between 0 and 5000),
  combo      integer not null default 0 check (combo between 0 and 5000),
  cause      text check (char_length(cause) <= 30),
  created_at timestamptz not null default now(),
  -- 1スワイプで取れる最大点は 300×4倍 = 1200点。それを超えるスコアは受け付けない
  constraint score_plausible check (score <= (n + 1) * 1200),
  constraint combo_plausible check (combo <= n + 1)
);

create index if not exists scores_score_idx on public.scores (score desc, created_at);

-- 誰でも「読む」と「追加する」だけできる（書き換え・削除はできない）
alter table public.scores enable row level security;

drop policy if exists "anyone can read scores" on public.scores;
create policy "anyone can read scores" on public.scores
  for select to anon, authenticated using (true);

drop policy if exists "anyone can add a score" on public.scores;
create policy "anyone can add a score" on public.scores
  for insert to anon, authenticated with check (true);

grant select, insert on public.scores to anon, authenticated;
