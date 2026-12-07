-- Move daily briefings to 7:00 AM ET (pre-market) + 9:00 PM ET (post-extended-hours),
-- every day of the week, to reflect near-24h market trading.
--
-- The same DST-proof double-schedule pattern from 20260712173958 applies:
-- each slot gets an EDT-aligned and EST-aligned UTC job, both guarded by
-- `now() AT TIME ZONE 'America/New_York'` so exactly one fires per day.
--
-- UTC conversions:
--   7:00 AM EDT (UTC-4) = 11:00 UTC  |  7:00 AM EST (UTC-5) = 12:00 UTC
--   9:00 PM EDT (UTC-4) = 01:00 UTC+ |  9:00 PM EST (UTC-5) = 02:00 UTC+
--   (the +1 day crossing is harmless — the ET guard confirms the correct hour)
--
-- The slot is passed explicitly in the body so the edge function never has to
-- guess from the ET hour. Weekend-aware prompts are handled inside the function
-- via isWeekend detection; slot names "morning" and "evening" apply all 7 days.

-- ── Remove all existing daily-briefing jobs ──────────────────────────────────
SELECT cron.unschedule(jobid)
FROM cron.job
WHERE jobname IN (
  'daily-briefing-morning', 'daily-briefing-evening',
  'daily-briefing-saturday', 'daily-briefing-sunday',
  'daily-briefing-morning-edt', 'daily-briefing-morning-est',
  'daily-briefing-evening-edt', 'daily-briefing-evening-est',
  'daily-briefing-saturday-edt', 'daily-briefing-saturday-est',
  'daily-briefing-sunday-edt', 'daily-briefing-sunday-est'
);

-- ── Morning briefing: 7:00 AM ET, every day ──────────────────────────────────
SELECT cron.schedule('daily-briefing-morning-edt', '0 11 * * *',
$$SELECT net.http_post(
    url := 'https://mprbbjgrshfbupheuscn.supabase.co/functions/v1/market-summary',
    headers := '{"Content-Type":"application/json","x-cron-secret":"arkline-cron-2026"}'::jsonb,
    body := '{"slot":"morning"}'::jsonb)
  WHERE EXTRACT(HOUR FROM now() AT TIME ZONE 'America/New_York') = 7$$);

SELECT cron.schedule('daily-briefing-morning-est', '0 12 * * *',
$$SELECT net.http_post(
    url := 'https://mprbbjgrshfbupheuscn.supabase.co/functions/v1/market-summary',
    headers := '{"Content-Type":"application/json","x-cron-secret":"arkline-cron-2026"}'::jsonb,
    body := '{"slot":"morning"}'::jsonb)
  WHERE EXTRACT(HOUR FROM now() AT TIME ZONE 'America/New_York') = 7$$);

-- ── Evening briefing: 9:00 PM ET, every day ──────────────────────────────────
-- 9 PM ET fires at 01:00 UTC (EDT) or 02:00 UTC (EST) the following UTC day;
-- the ET hour guard (= 21) keeps it honest.
SELECT cron.schedule('daily-briefing-evening-edt', '0 1 * * *',
$$SELECT net.http_post(
    url := 'https://mprbbjgrshfbupheuscn.supabase.co/functions/v1/market-summary',
    headers := '{"Content-Type":"application/json","x-cron-secret":"arkline-cron-2026"}'::jsonb,
    body := '{"slot":"evening"}'::jsonb)
  WHERE EXTRACT(HOUR FROM now() AT TIME ZONE 'America/New_York') = 21$$);

SELECT cron.schedule('daily-briefing-evening-est', '0 2 * * *',
$$SELECT net.http_post(
    url := 'https://mprbbjgrshfbupheuscn.supabase.co/functions/v1/market-summary',
    headers := '{"Content-Type":"application/json","x-cron-secret":"arkline-cron-2026"}'::jsonb,
    body := '{"slot":"evening"}'::jsonb)
  WHERE EXTRACT(HOUR FROM now() AT TIME ZONE 'America/New_York') = 21$$);
