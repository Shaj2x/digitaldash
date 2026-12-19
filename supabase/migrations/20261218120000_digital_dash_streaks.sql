-- Digital Dash: Dashes and Dash Streaks.
-- A Dash is a small card you send a friend about what you're working on. Both friends sending each
-- other at least one Dash on the same streak day grows your streak; a missed day resets it.
-- Safe to run more than once. Every table has row level security; everything that touches another
-- person goes through the functions below, which only work between accepted friends.

-- One row per Dash. Gone 24 hours after it was sent.
CREATE TABLE IF NOT EXISTS public.dash_dashes (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  sender UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  recipient UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  body TEXT NOT NULL CHECK (char_length(body) BETWEEN 1 AND 60),
  minutes INTEGER NOT NULL DEFAULT 0 CHECK (minutes BETWEEN 0 AND 1440),     -- focus minutes today, filled in by the app
  sessions INTEGER NOT NULL DEFAULT 0 CHECK (sessions BETWEEN 0 AND 99),     -- focus sessions today
  live_left INTEGER NOT NULL DEFAULT 0 CHECK (live_left BETWEEN 0 AND 600),  -- minutes left in a focus running when sent
  mood TEXT CHECK (mood IN ('focused','hyped','chill','tired','stressed')),
  created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT now(),
  expires_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT now() + interval '24 hours',
  opened_at TIMESTAMP WITH TIME ZONE,
  CHECK (sender <> recipient)
);
ALTER TABLE public.dash_dashes ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "People read Dashes they sent or got" ON public.dash_dashes;
CREATE POLICY "People read Dashes they sent or got" ON public.dash_dashes FOR SELECT TO authenticated USING (auth.uid() IN (sender, recipient));
CREATE INDEX IF NOT EXISTS dash_dashes_recipient ON public.dash_dashes (recipient, created_at DESC);
CREATE INDEX IF NOT EXISTS dash_dashes_sender ON public.dash_dashes (sender, created_at DESC);
CREATE INDEX IF NOT EXISTS dash_dashes_expires ON public.dash_dashes (expires_at);

-- One row per pair of friends (a < b). Days are dates in the pair's time zone (tz).
CREATE TABLE IF NOT EXISTS public.dash_streaks (
  a UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  b UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  count INTEGER NOT NULL DEFAULT 0 CHECK (count >= 0),
  best INTEGER NOT NULL DEFAULT 0 CHECK (best >= 0),
  last_day DATE,          -- the last streak day the streak grew
  a_day DATE,             -- the last streak day a sent b a Dash
  b_day DATE,             -- the last streak day b sent a a Dash
  tz TEXT NOT NULL DEFAULT 'UTC',
  updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT now(),
  PRIMARY KEY (a, b),
  CHECK (a < b)
);
ALTER TABLE public.dash_streaks ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "People read their own streaks" ON public.dash_streaks;
CREATE POLICY "People read their own streaks" ON public.dash_streaks FOR SELECT TO authenticated USING (auth.uid() IN (a, b));
CREATE INDEX IF NOT EXISTS dash_streaks_b ON public.dash_streaks (b);

-- Notification choices for Dashes (both on unless turned off).
CREATE TABLE IF NOT EXISTS public.dash_dash_prefs (
  user_id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  push_dashes BOOLEAN NOT NULL DEFAULT true,     -- "Nova sent you a Dash"
  push_streaks BOOLEAN NOT NULL DEFAULT true,    -- "Your streak with Nova ends soon"
  updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT now()
);
ALTER TABLE public.dash_dash_prefs ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "People read their own Dash settings" ON public.dash_dash_prefs;
CREATE POLICY "People read their own Dash settings" ON public.dash_dash_prefs FOR SELECT TO authenticated USING (auth.uid() = user_id);

-- A valid IANA time zone name, or UTC.
CREATE OR REPLACE FUNCTION public.dash_tz(p_tz TEXT)
RETURNS TEXT LANGUAGE sql STABLE SET search_path = public AS $$
  SELECT CASE WHEN p_tz IS NOT NULL AND char_length(p_tz) <= 64 AND EXISTS (SELECT 1 FROM pg_timezone_names WHERE name = p_tz) THEN p_tz ELSE 'UTC' END;
$$;

-- A streak as one person sees it: a missed full day already counts as broken.
CREATE OR REPLACE FUNCTION public.dash_streak_view(s public.dash_streaks, me UUID)
RETURNS JSONB LANGUAGE sql STABLE SET search_path = public AS $$
  WITH d AS (SELECT (now() AT TIME ZONE s.tz)::date AS today)
  SELECT jsonb_build_object(
    'user_id', CASE WHEN s.a = me THEN s.b ELSE s.a END,
    'count', CASE WHEN s.last_day IS NOT NULL AND s.last_day >= d.today - 1 THEN s.count ELSE 0 END,
    'best', s.best,
    'me_sent', coalesce((CASE WHEN s.a = me THEN s.a_day ELSE s.b_day END) = d.today, false),
    'they_sent', coalesce((CASE WHEN s.a = me THEN s.b_day ELSE s.a_day END) = d.today, false),
    'grew_today', coalesce(s.last_day = d.today, false),
    -- when today's streak day ends, as a timestamp everyone can show in their own time
    'ends_at', ((d.today + 1)::timestamp AT TIME ZONE s.tz),
    'tz', s.tz)
  FROM d;
$$;

-- Send a Dash to one or more friends (up to 20). Returns each friend's streak after the send.
CREATE OR REPLACE FUNCTION public.dash_dash_send(p_to UUID[], p_body TEXT, p_minutes INTEGER, p_sessions INTEGER, p_live_left INTEGER, p_mood TEXT, p_tz TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  me UUID := auth.uid();
  other UUID;
  body TEXT := btrim(regexp_replace(coalesce(p_body, ''), '[\x00-\x1f\x7f]+', ' ', 'g'));
  tz TEXT := public.dash_tz(p_tz);
  s public.dash_streaks;
  today DATE;
  grew BOOLEAN;
  milestone INTEGER;
  my_name TEXT;
  out JSONB := '[]'::jsonb;
  dash_id UUID;
  ends TIMESTAMP WITH TIME ZONE;
BEGIN
  IF me IS NULL THEN RAISE EXCEPTION 'Not signed in'; END IF;
  IF p_to IS NULL OR cardinality(p_to) = 0 THEN RAISE EXCEPTION 'Pick a friend'; END IF;
  IF cardinality(p_to) > 20 THEN RAISE EXCEPTION 'Send to 20 friends at most'; END IF;
  body := left(body, 60);
  IF body = '' THEN RAISE EXCEPTION 'Say what you''re working on'; END IF;
  IF (SELECT count(*) FROM public.dash_dashes WHERE sender = me AND created_at > now() - interval '24 hours') + cardinality(p_to) > 60 THEN
    RAISE EXCEPTION 'That''s a lot of Dashes today. Try again tomorrow';
  END IF;
  SELECT name INTO my_name FROM public.dash_profiles WHERE user_id = me;
  IF my_name IS NULL THEN RAISE EXCEPTION 'Set up your friends profile first'; END IF;
  -- tidy up: expired Dashes go
  DELETE FROM public.dash_dashes WHERE expires_at < now() - interval '1 hour';

  FOREACH other IN ARRAY (SELECT array_agg(DISTINCT x) FROM unnest(p_to) x) LOOP
    IF other = me OR NOT EXISTS (SELECT 1 FROM public.dash_friends f WHERE f.a = least(me, other) AND f.b = greatest(me, other) AND f.status = 'accepted') THEN
      out := out || jsonb_build_object('user_id', other, 'error', 'not_friends');
      CONTINUE;
    END IF;
    IF (SELECT count(*) FROM public.dash_dashes WHERE sender = me AND recipient = other AND created_at > now() - interval '1 minute') >= 5 THEN
      out := out || jsonb_build_object('user_id', other, 'error', 'too_fast');
      CONTINUE;
    END IF;

    INSERT INTO public.dash_dashes (sender, recipient, body, minutes, sessions, live_left, mood)
    VALUES (me, other, body, greatest(0, least(1440, coalesce(p_minutes, 0))), greatest(0, least(99, coalesce(p_sessions, 0))),
            greatest(0, least(600, coalesce(p_live_left, 0))), CASE WHEN p_mood IN ('focused','hyped','chill','tired','stressed') THEN p_mood END)
    RETURNING id INTO dash_id;

    -- the streak row (first Dash between the two sets the pair's time zone to the sender's)
    INSERT INTO public.dash_streaks (a, b, tz) VALUES (least(me, other), greatest(me, other), tz) ON CONFLICT (a, b) DO NOTHING;
    SELECT * INTO s FROM public.dash_streaks WHERE a = least(me, other) AND b = greatest(me, other) FOR UPDATE;
    today := (now() AT TIME ZONE s.tz)::date;
    IF s.last_day IS NULL OR s.last_day < today - 1 THEN s.count := 0; END IF;   -- a missed day breaks it
    IF s.a = me THEN s.a_day := today; ELSE s.b_day := today; END IF;
    grew := coalesce(s.a_day = today AND s.b_day = today, false) AND s.last_day IS DISTINCT FROM today;
    IF grew THEN s.count := s.count + 1; s.last_day := today; s.best := greatest(s.best, s.count); END IF;
    UPDATE public.dash_streaks SET count = s.count, best = s.best, last_day = s.last_day, a_day = s.a_day, b_day = s.b_day, updated_at = now()
      WHERE a = s.a AND b = s.b;
    milestone := CASE WHEN grew AND s.count IN (3, 7, 30, 100, 365) THEN s.count END;
    ends := ((today + 1)::timestamp AT TIME ZONE s.tz);

    -- push to the friend (unless they turned it off)
    IF coalesce((SELECT push_dashes FROM public.dash_dash_prefs WHERE user_id = other), true) THEN
      INSERT INTO public.dash_reminders (id, user_id, at, kind, title, body, tag, url)
      VALUES ('dash:' || dash_id, other, now(), 'dash', my_name || ' sent you a Dash',
              CASE WHEN s.count > 0 THEN '🔥 ' || s.count || ' · ' ELSE '' END || body, 'dash-' || me, '/digital-dash#friends')
      ON CONFLICT DO NOTHING;
    END IF;
    -- I've sent today: my own "streak ends soon" reminder for this friend isn't needed any more
    DELETE FROM public.dash_reminders WHERE user_id = me AND id = 'dstreak:' || other || ':' || today AND sent_at IS NULL;
    -- they haven't sent today and the streak is alive: remind them 4 hours before the day ends
    IF NOT grew AND s.count > 0 AND (CASE WHEN s.a = me THEN s.b_day ELSE s.a_day END) IS DISTINCT FROM today
       AND ends - interval '4 hours' > now() AND coalesce((SELECT push_streaks FROM public.dash_dash_prefs WHERE user_id = other), true) THEN
      INSERT INTO public.dash_reminders (id, user_id, at, kind, title, body, tag, url)
      VALUES ('dstreak:' || me || ':' || today, other, ends - interval '4 hours', 'dashstreak', '⏳ Your streak with ' || my_name || ' ends soon',
              'Send ' || my_name || ' a Dash to keep your 🔥 ' || s.count, 'dstreak-' || me, '/digital-dash#friends')
      ON CONFLICT DO NOTHING;
    END IF;

    -- the streak grew: tomorrow, remind both of them 4 hours before the day ends (each reminder goes once that person sends)
    IF grew AND ends + interval '20 hours' > now() THEN
      INSERT INTO public.dash_reminders (id, user_id, at, kind, title, body, tag, url)
      SELECT 'dstreak:' || f || ':' || (today + 1), u, ends + interval '20 hours', 'dashstreak', '⏳ Your streak with ' || n || ' ends soon',
             'Send ' || n || ' a Dash to keep your 🔥 ' || s.count, 'dstreak-' || f, '/digital-dash#friends'
      FROM (VALUES (me, other, (SELECT name FROM public.dash_profiles WHERE user_id = other)), (other, me, my_name)) v(u, f, n)
      WHERE coalesce((SELECT push_streaks FROM public.dash_dash_prefs WHERE user_id = v.u), true)
      ON CONFLICT DO NOTHING;
    END IF;
    out := out || (public.dash_streak_view(s, me) || jsonb_build_object('dash_id', dash_id, 'grew', grew, 'milestone', milestone));
  END LOOP;
  RETURN out;
END $$;

-- Dashes sent to me that haven't expired, newest first, named from my friends list.
CREATE OR REPLACE FUNCTION public.dash_dash_inbox()
RETURNS TABLE (id UUID, sender UUID, name TEXT, body TEXT, minutes INTEGER, sessions INTEGER, live_left INTEGER, mood TEXT, created_at TIMESTAMP WITH TIME ZONE, opened_at TIMESTAMP WITH TIME ZONE)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT d.id, d.sender, p.name, d.body, d.minutes, d.sessions, d.live_left, d.mood, d.created_at, d.opened_at
  FROM public.dash_dashes d
  JOIN public.dash_profiles p ON p.user_id = d.sender
  JOIN public.dash_friends f ON f.a = least(d.sender, d.recipient) AND f.b = greatest(d.sender, d.recipient) AND f.status = 'accepted'
  WHERE d.recipient = auth.uid() AND d.expires_at > now()
  ORDER BY d.created_at DESC
  LIMIT 100;
$$;

-- Mark a Dash I got as opened.
CREATE OR REPLACE FUNCTION public.dash_dash_open(p_id UUID)
RETURNS VOID LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  UPDATE public.dash_dashes SET opened_at = coalesce(opened_at, now()) WHERE id = p_id AND recipient = auth.uid();
$$;

-- My streaks with friends (only pairs that have one).
CREATE OR REPLACE FUNCTION public.dash_streaks_list()
RETURNS SETOF JSONB LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT public.dash_streak_view(s, auth.uid())
  FROM public.dash_streaks s
  JOIN public.dash_friends f ON f.a = s.a AND f.b = s.b AND f.status = 'accepted'
  WHERE auth.uid() IN (s.a, s.b);
$$;

-- Read and save my Dash notification choices.
CREATE OR REPLACE FUNCTION public.dash_dash_prefs_get()
RETURNS JSONB LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT jsonb_build_object('push_dashes', coalesce(p.push_dashes, true), 'push_streaks', coalesce(p.push_streaks, true))
  FROM (SELECT 1) one LEFT JOIN public.dash_dash_prefs p ON p.user_id = auth.uid();
$$;
CREATE OR REPLACE FUNCTION public.dash_dash_prefs_save(p_dashes BOOLEAN, p_streaks BOOLEAN)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Not signed in'; END IF;
  INSERT INTO public.dash_dash_prefs (user_id, push_dashes, push_streaks) VALUES (auth.uid(), coalesce(p_dashes, true), coalesce(p_streaks, true))
  ON CONFLICT (user_id) DO UPDATE SET push_dashes = excluded.push_dashes, push_streaks = excluded.push_streaks, updated_at = now();
  IF NOT coalesce(p_streaks, true) THEN DELETE FROM public.dash_reminders WHERE user_id = auth.uid() AND kind = 'dashstreak' AND sent_at IS NULL; END IF;
END $$;

DO $$ DECLARE f TEXT; BEGIN
  FOREACH f IN ARRAY ARRAY['dash_dash_send(uuid[],text,integer,integer,integer,text,text)','dash_dash_inbox()','dash_dash_open(uuid)','dash_streaks_list()','dash_dash_prefs_get()','dash_dash_prefs_save(boolean,boolean)'] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION public.%s FROM PUBLIC, anon', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION public.%s TO authenticated', f);
  END LOOP;
  -- the view and time zone helpers are only used inside the functions above
  EXECUTE 'REVOKE ALL ON FUNCTION public.dash_streak_view(public.dash_streaks, uuid) FROM PUBLIC, anon, authenticated';
END $$;
