-- Baseline: the live BattleRoyale schema on 2026-12-29, before keepalive_ping.
-- Recorded as applied on the live project. Do not run it there.


SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

COMMENT ON SCHEMA "public" IS 'standard public schema';

CREATE EXTENSION IF NOT EXISTS "pg_stat_statements" WITH SCHEMA "extensions";

CREATE EXTENSION IF NOT EXISTS "pgcrypto" WITH SCHEMA "extensions";

CREATE EXTENSION IF NOT EXISTS "supabase_vault" WITH SCHEMA "vault";

CREATE EXTENSION IF NOT EXISTS "uuid-ossp" WITH SCHEMA "extensions";

CREATE OR REPLACE FUNCTION "public"."rls_auto_enable"() RETURNS "event_trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog'
    AS $$
DECLARE
  cmd record;
BEGIN
  FOR cmd IN
    SELECT *
    FROM pg_event_trigger_ddl_commands()
    WHERE command_tag IN ('CREATE TABLE', 'CREATE TABLE AS', 'SELECT INTO')
      AND object_type IN ('table','partitioned table')
  LOOP
     IF cmd.schema_name IS NOT NULL AND cmd.schema_name IN ('public') AND cmd.schema_name NOT IN ('pg_catalog','information_schema') AND cmd.schema_name NOT LIKE 'pg_toast%' AND cmd.schema_name NOT LIKE 'pg_temp%' THEN
      BEGIN
        EXECUTE format('alter table if exists %s enable row level security', cmd.object_identity);
        RAISE LOG 'rls_auto_enable: enabled RLS on %', cmd.object_identity;
      EXCEPTION
        WHEN OTHERS THEN
          RAISE LOG 'rls_auto_enable: failed to enable RLS on %', cmd.object_identity;
      END;
     ELSE
        RAISE LOG 'rls_auto_enable: skip % (either system schema or not in enforced list: %.)', cmd.object_identity, cmd.schema_name;
     END IF;
  END LOOP;
END;
$$;

ALTER FUNCTION "public"."rls_auto_enable"() OWNER TO "postgres";

CREATE OR REPLACE FUNCTION "public"."start_match"("p_difficulty" "text") RETURNS "uuid"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    AS $$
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

ALTER FUNCTION "public"."start_match"("p_difficulty" "text") OWNER TO "postgres";

CREATE OR REPLACE FUNCTION "public"."submit_match"("p_run" "uuid", "p_player_name" "text", "p_kills" integer, "p_survival_seconds" integer, "p_won" boolean) RETURNS integer
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    AS $_$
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
$_$;

ALTER FUNCTION "public"."submit_match"("p_run" "uuid", "p_player_name" "text", "p_kills" integer, "p_survival_seconds" integer, "p_won" boolean) OWNER TO "postgres";

SET default_tablespace = '';

SET default_table_access_method = "heap";

CREATE TABLE IF NOT EXISTS "public"."donations" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "scholarship_id" "uuid",
    "donor_id" "uuid",
    "amount" numeric DEFAULT 0 NOT NULL,
    "tx_hash" "text",
    "network" "text",
    "created_at" timestamp with time zone DEFAULT "now"(),
    "is_demo" boolean DEFAULT false
);

ALTER TABLE "public"."donations" OWNER TO "postgres";

CREATE TABLE IF NOT EXISTS "public"."donors" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid",
    "display_name" "text",
    "created_at" timestamp with time zone DEFAULT "now"(),
    "is_demo" boolean DEFAULT false
);

ALTER TABLE "public"."donors" OWNER TO "postgres";

CREATE TABLE IF NOT EXISTS "public"."keepalive" (
    "id" integer NOT NULL
);

ALTER TABLE "public"."keepalive" OWNER TO "postgres";

CREATE TABLE IF NOT EXISTS "public"."match_results" (
    "id" bigint NOT NULL,
    "player_name" "text" NOT NULL,
    "difficulty" "text" NOT NULL,
    "score" integer NOT NULL,
    "kills" integer NOT NULL,
    "survival_time_seconds" integer NOT NULL,
    "result" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);

ALTER TABLE "public"."match_results" OWNER TO "postgres";

ALTER TABLE "public"."match_results" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."match_results_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE IF NOT EXISTS "public"."match_runs" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "difficulty" "text" NOT NULL,
    "started_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "submitted" boolean DEFAULT false NOT NULL,
    CONSTRAINT "match_runs_difficulty_check" CHECK (("difficulty" = ANY (ARRAY['EASY'::"text", 'MEDIUM'::"text", 'HARD'::"text"])))
);

ALTER TABLE "public"."match_runs" OWNER TO "postgres";

CREATE TABLE IF NOT EXISTS "public"."milestones" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "scholarship_id" "uuid",
    "title" "text" NOT NULL,
    "description" "text",
    "sequence" integer DEFAULT 1,
    "achieved" boolean DEFAULT false,
    "evidence_url" "text",
    "created_at" timestamp with time zone DEFAULT "now"(),
    "is_demo" boolean DEFAULT false
);

ALTER TABLE "public"."milestones" OWNER TO "postgres";

CREATE TABLE IF NOT EXISTS "public"."scholarships" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "title" "text" NOT NULL,
    "description" "text",
    "student_id" "uuid",
    "country" "text",
    "field" "text",
    "year" integer,
    "goal" numeric DEFAULT 0,
    "raised" numeric DEFAULT 0,
    "milestones" "jsonb" DEFAULT '[]'::"jsonb",
    "verified" boolean DEFAULT false,
    "created_at" timestamp with time zone DEFAULT "now"(),
    "institution_name" "text",
    "student_wallet" "text",
    "is_demo" boolean DEFAULT false
);

ALTER TABLE "public"."scholarships" OWNER TO "postgres";

CREATE TABLE IF NOT EXISTS "public"."users" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "display_name" "text",
    "email" "text",
    "avatar_url" "text",
    "role" "text" DEFAULT 'user'::"text",
    "created_at" timestamp with time zone DEFAULT "now"(),
    "is_demo" boolean DEFAULT false
);

ALTER TABLE "public"."users" OWNER TO "postgres";

CREATE TABLE IF NOT EXISTS "public"."verifications" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "scholarship_id" "uuid",
    "verified_by" "uuid",
    "notes" "text",
    "created_at" timestamp with time zone DEFAULT "now"(),
    "is_demo" boolean DEFAULT false
);

ALTER TABLE "public"."verifications" OWNER TO "postgres";

ALTER TABLE ONLY "public"."donations"
    ADD CONSTRAINT "donations_pkey" PRIMARY KEY ("id");

ALTER TABLE ONLY "public"."donors"
    ADD CONSTRAINT "donors_pkey" PRIMARY KEY ("id");

ALTER TABLE ONLY "public"."keepalive"
    ADD CONSTRAINT "keepalive_pkey" PRIMARY KEY ("id");

ALTER TABLE ONLY "public"."match_results"
    ADD CONSTRAINT "match_results_pkey" PRIMARY KEY ("id");

ALTER TABLE ONLY "public"."match_runs"
    ADD CONSTRAINT "match_runs_pkey" PRIMARY KEY ("id");

ALTER TABLE ONLY "public"."milestones"
    ADD CONSTRAINT "milestones_pkey" PRIMARY KEY ("id");

ALTER TABLE ONLY "public"."scholarships"
    ADD CONSTRAINT "scholarships_pkey" PRIMARY KEY ("id");

ALTER TABLE ONLY "public"."users"
    ADD CONSTRAINT "users_pkey" PRIMARY KEY ("id");

ALTER TABLE ONLY "public"."verifications"
    ADD CONSTRAINT "verifications_pkey" PRIMARY KEY ("id");

CREATE INDEX "idx_donations_donor_id" ON "public"."donations" USING "btree" ("donor_id");

CREATE INDEX "idx_donations_scholarship" ON "public"."donations" USING "btree" ("scholarship_id");

CREATE INDEX "idx_donors_user_id" ON "public"."donors" USING "btree" ("user_id");

CREATE INDEX "idx_milestones_scholarship" ON "public"."milestones" USING "btree" ("scholarship_id");

CREATE INDEX "idx_scholarships_created_at" ON "public"."scholarships" USING "btree" ("created_at" DESC);

CREATE INDEX "idx_scholarships_student_id" ON "public"."scholarships" USING "btree" ("student_id");

CREATE INDEX "idx_verifications_scholarship" ON "public"."verifications" USING "btree" ("scholarship_id");

CREATE INDEX "idx_verifications_verified_by" ON "public"."verifications" USING "btree" ("verified_by");

ALTER TABLE ONLY "public"."donations"
    ADD CONSTRAINT "donations_donor_id_fkey" FOREIGN KEY ("donor_id") REFERENCES "public"."donors"("id") ON DELETE SET NULL;

ALTER TABLE ONLY "public"."donations"
    ADD CONSTRAINT "donations_scholarship_id_fkey" FOREIGN KEY ("scholarship_id") REFERENCES "public"."scholarships"("id") ON DELETE CASCADE;

ALTER TABLE ONLY "public"."donors"
    ADD CONSTRAINT "donors_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE SET NULL;

ALTER TABLE ONLY "public"."milestones"
    ADD CONSTRAINT "milestones_scholarship_id_fkey" FOREIGN KEY ("scholarship_id") REFERENCES "public"."scholarships"("id") ON DELETE CASCADE;

ALTER TABLE ONLY "public"."scholarships"
    ADD CONSTRAINT "scholarships_student_id_fkey" FOREIGN KEY ("student_id") REFERENCES "public"."users"("id") ON DELETE SET NULL;

ALTER TABLE ONLY "public"."verifications"
    ADD CONSTRAINT "verifications_scholarship_id_fkey" FOREIGN KEY ("scholarship_id") REFERENCES "public"."scholarships"("id") ON DELETE CASCADE;

ALTER TABLE ONLY "public"."verifications"
    ADD CONSTRAINT "verifications_verified_by_fkey" FOREIGN KEY ("verified_by") REFERENCES "public"."users"("id");

CREATE POLICY "Allow public read" ON "public"."match_results" FOR SELECT TO "anon" USING (true);

CREATE POLICY "Allow public read donations" ON "public"."donations" FOR SELECT USING (true);

CREATE POLICY "Allow public read donors" ON "public"."donors" FOR SELECT USING (true);

CREATE POLICY "Allow public read milestones" ON "public"."milestones" FOR SELECT USING (true);

CREATE POLICY "Allow public read scholarships" ON "public"."scholarships" FOR SELECT USING (true);

CREATE POLICY "Allow public read users" ON "public"."users" FOR SELECT USING (true);

CREATE POLICY "Allow public read verifications" ON "public"."verifications" FOR SELECT USING (true);

ALTER TABLE "public"."donations" ENABLE ROW LEVEL SECURITY;

ALTER TABLE "public"."donors" ENABLE ROW LEVEL SECURITY;

ALTER TABLE "public"."keepalive" ENABLE ROW LEVEL SECURITY;

ALTER TABLE "public"."match_results" ENABLE ROW LEVEL SECURITY;

ALTER TABLE "public"."match_runs" ENABLE ROW LEVEL SECURITY;

ALTER TABLE "public"."milestones" ENABLE ROW LEVEL SECURITY;

CREATE POLICY "read keepalive" ON "public"."keepalive" FOR SELECT USING (true);

ALTER TABLE "public"."scholarships" ENABLE ROW LEVEL SECURITY;

ALTER TABLE "public"."users" ENABLE ROW LEVEL SECURITY;

ALTER TABLE "public"."verifications" ENABLE ROW LEVEL SECURITY;

ALTER PUBLICATION "supabase_realtime" OWNER TO "postgres";

GRANT USAGE ON SCHEMA "public" TO "postgres";
GRANT USAGE ON SCHEMA "public" TO "anon";
GRANT USAGE ON SCHEMA "public" TO "authenticated";
GRANT USAGE ON SCHEMA "public" TO "service_role";

-- Clear Supabase's default grants, so only the live grants below remain
revoke all on all tables in schema public from anon, authenticated, service_role;
revoke all on all sequences in schema public from anon, authenticated, service_role;
do $baseline$
declare f regprocedure;
begin
  -- functions that belong to an extension are left alone
  for f in select p.oid from pg_proc p where p.pronamespace = 'public'::regnamespace
    and not exists (select 1 from pg_depend d where d.classid = 'pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e')
  loop
    execute format('revoke all on routine %s from anon, authenticated, service_role', f);
  end loop;
end $baseline$;

GRANT ALL ON FUNCTION "public"."rls_auto_enable"() TO "anon";
GRANT ALL ON FUNCTION "public"."rls_auto_enable"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."rls_auto_enable"() TO "service_role";

REVOKE ALL ON FUNCTION "public"."start_match"("p_difficulty" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."start_match"("p_difficulty" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."start_match"("p_difficulty" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."start_match"("p_difficulty" "text") TO "service_role";

REVOKE ALL ON FUNCTION "public"."submit_match"("p_run" "uuid", "p_player_name" "text", "p_kills" integer, "p_survival_seconds" integer, "p_won" boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."submit_match"("p_run" "uuid", "p_player_name" "text", "p_kills" integer, "p_survival_seconds" integer, "p_won" boolean) TO "anon";
GRANT ALL ON FUNCTION "public"."submit_match"("p_run" "uuid", "p_player_name" "text", "p_kills" integer, "p_survival_seconds" integer, "p_won" boolean) TO "authenticated";
GRANT ALL ON FUNCTION "public"."submit_match"("p_run" "uuid", "p_player_name" "text", "p_kills" integer, "p_survival_seconds" integer, "p_won" boolean) TO "service_role";

GRANT ALL ON TABLE "public"."donations" TO "anon";
GRANT ALL ON TABLE "public"."donations" TO "authenticated";
GRANT ALL ON TABLE "public"."donations" TO "service_role";

GRANT ALL ON TABLE "public"."donors" TO "anon";
GRANT ALL ON TABLE "public"."donors" TO "authenticated";
GRANT ALL ON TABLE "public"."donors" TO "service_role";

GRANT ALL ON TABLE "public"."keepalive" TO "anon";
GRANT ALL ON TABLE "public"."keepalive" TO "authenticated";
GRANT ALL ON TABLE "public"."keepalive" TO "service_role";

GRANT SELECT,REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."match_results" TO "anon";
GRANT SELECT,REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."match_results" TO "authenticated";
GRANT ALL ON TABLE "public"."match_results" TO "service_role";

GRANT ALL ON SEQUENCE "public"."match_results_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."match_results_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."match_results_id_seq" TO "service_role";

GRANT ALL ON TABLE "public"."match_runs" TO "service_role";

GRANT ALL ON TABLE "public"."milestones" TO "anon";
GRANT ALL ON TABLE "public"."milestones" TO "authenticated";
GRANT ALL ON TABLE "public"."milestones" TO "service_role";

GRANT ALL ON TABLE "public"."scholarships" TO "anon";
GRANT ALL ON TABLE "public"."scholarships" TO "authenticated";
GRANT ALL ON TABLE "public"."scholarships" TO "service_role";

GRANT ALL ON TABLE "public"."users" TO "anon";
GRANT ALL ON TABLE "public"."users" TO "authenticated";
GRANT ALL ON TABLE "public"."users" TO "service_role";

GRANT ALL ON TABLE "public"."verifications" TO "anon";
GRANT ALL ON TABLE "public"."verifications" TO "authenticated";
GRANT ALL ON TABLE "public"."verifications" TO "service_role";

ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "service_role";

ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "service_role";

ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "service_role";


-- Turns RLS on for every new public table
create event trigger ensure_rls on ddl_command_end
  when tag in ('CREATE TABLE', 'CREATE TABLE AS', 'SELECT INTO')
  execute function public.rls_auto_enable();

reset all;
