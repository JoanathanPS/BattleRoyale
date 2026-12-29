-- users has an email column and was readable by anyone. The old FundMeUp site only counts its rows.
drop policy "Allow public read users" on public.users;
-- Runs from an event trigger, never through the API
revoke execute on function public.rls_auto_enable() from public, anon, authenticated;
