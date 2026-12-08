-- Fix three issues in the subscriptions table and is_user_subscribed RPC:
--
-- 1. STATUS CONSTRAINT: The revenuecat-webhook writes status='expired' on
--    EXPIRATION events, but the original CHECK constraint only allowed
--    ('active', 'past_due', 'canceled', 'trialing', 'incomplete'). Every
--    EXPIRATION event was 500-ing and the row was staying 'active' forever,
--    giving expired subscribers permanent access. Add 'expired'.
--
-- 2. COMPOSITE INDEX: is_user_subscribed() filters on (user_id, status,
--    current_period_end). The old index covered only user_id.
--
-- 3. GRACE PERIOD: Apple retries failed payments for up to 16 days before
--    sending EXPIRATION. During that window, status='past_due' but the user
--    should retain access — Apple is still trying to charge them. The old
--    RPC locked users out the moment a payment failed. Include 'past_due'
--    rows where current_period_end is within the last 16 days.

-- ── 1. Widen status CHECK constraint ────────────────────────────────────────
ALTER TABLE public.subscriptions
  DROP CONSTRAINT IF EXISTS subscriptions_status_check;

ALTER TABLE public.subscriptions
  ADD CONSTRAINT subscriptions_status_check
  CHECK (status IN ('active', 'past_due', 'canceled', 'trialing', 'incomplete', 'expired'));

-- ── 2. Composite index for access-check query ────────────────────────────────
CREATE INDEX IF NOT EXISTS idx_subscriptions_access_check
  ON public.subscriptions (user_id, status, current_period_end);

-- ── 3. Update is_user_subscribed to include past_due grace period ────────────
CREATE OR REPLACE FUNCTION public.is_user_subscribed(check_user_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.subscriptions
    WHERE user_id = check_user_id
      AND (
        -- Normal active/trialing access
        (
          status IN ('active', 'trialing')
          AND (current_period_end IS NULL OR current_period_end > now())
        )
        OR
        -- Past-due: Apple retries billing for up to 16 days before sending
        -- EXPIRATION. Keep the user in during that grace window so a single
        -- failed payment charge doesn't instantly lock them out.
        (
          status = 'past_due'
          AND current_period_end IS NOT NULL
          AND current_period_end > now() - INTERVAL '16 days'
        )
      )
  );
$$;

COMMENT ON FUNCTION public.is_user_subscribed(uuid) IS
  'Returns true if the user has an active, trialing, or grace-period past_due subscription from either Stripe or Apple IAP.';
