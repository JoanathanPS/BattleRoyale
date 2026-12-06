-- Scores are computed and checked on the server.
-- The game calls start_match() when a match begins and submit_match() when it ends.
-- Nobody can insert into match_results directly any more.

create table if not exists public.match_runs (
    id uuid primary key default gen_random_uuid(),
    difficulty text not null check (difficulty in ('EASY', 'MEDIUM', 'HARD')),
    started_at timestamptz not null default now(),
    submitted boolean not null default false
);
alter table public.match_runs enable row level security;
revoke all on public.match_runs from anon, authenticated;

drop policy if exists "Allow public insert" on public.match_results;
revoke insert, update, delete on public.match_results from anon, authenticated;

-- Starts a match and returns its id. Unfinished runs older than a day are cleared out.
create or replace function public.start_match(p_difficulty text)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
    run_id uuid;
begin
    if p_difficulty not in ('EASY', 'MEDIUM', 'HARD') then
        raise exception 'unknown difficulty';
    end if;
    delete from public.match_runs where started_at < now() - interval '1 day';
    insert into public.match_runs (difficulty) values (p_difficulty) returning id into run_id;
    return run_id;
end;
$$;

-- Records a finished match once. Rejects results the clock or the bot count rule out,
-- and computes the score here: 100 per kill, 500 for a win, 10 per second survived.
create or replace function public.submit_match(
    p_run uuid,
    p_player_name text,
    p_kills integer,
    p_survival_seconds integer,
    p_won boolean
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
    run public.match_runs;
    bots integer;
    elapsed double precision;
    clean_name text;
    final_score integer;
begin
    select * into run from public.match_runs where id = p_run for update;
    if not found or run.submitted or run.started_at < now() - interval '1 hour' then
        raise exception 'unknown or finished match';
    end if;

    bots := case run.difficulty when 'EASY' then 5 when 'MEDIUM' then 12 else 20 end;
    elapsed := extract(epoch from now() - run.started_at);

    -- A few seconds of slack for network delay; no match can outlast the zone by much.
    if p_survival_seconds is null or p_survival_seconds < 0 or p_survival_seconds > 900
            or p_survival_seconds > elapsed + 5 then
        raise exception 'survival time does not match the match clock';
    end if;
    if p_kills is null or p_kills < 0 or p_kills > bots then
        raise exception 'more kills than bots';
    end if;

    clean_name := btrim(coalesce(p_player_name, ''));
    if clean_name !~ '^[A-Za-z0-9 _-]{1,16}$' then
        clean_name := 'Player';
    end if;

    final_score := p_kills * 100 + (case when p_won then 500 else 0 end) + p_survival_seconds * 10;

    update public.match_runs set submitted = true where id = p_run;
    insert into public.match_results (player_name, difficulty, score, kills, survival_time_seconds, result)
    values (clean_name, run.difficulty, final_score, p_kills, p_survival_seconds,
            case when p_won then 'WIN' else 'LOSS' end);
    return final_score;
end;
$$;

revoke all on function public.start_match(text) from public;
revoke all on function public.submit_match(uuid, text, integer, integer, boolean) from public;
grant execute on function public.start_match(text) to anon, authenticated;
grant execute on function public.submit_match(uuid, text, integer, integer, boolean) to anon, authenticated;
