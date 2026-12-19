-- Digital Dash: photo Dashes. A Dash can carry one photo that each friend it was sent to can open once.
-- Run after 20261218120000_digital_dash_streaks.sql. Safe to run more than once.
--
-- Photos live in the private "dash-photos" bucket under "<sender id>/<random id>.webp" (or .jpg), already shrunk
-- and stripped of camera data by the app. Only the sender can upload to and delete from their own folder.
-- A friend can read a photo only while a Dash to them carries it, they haven't opened it yet, and it hasn't
-- expired (24 hours); opening it (dash_dash_photo_seen) ends their access. Senders' apps delete their own
-- photos after a day.

ALTER TABLE public.dash_dashes ADD COLUMN IF NOT EXISTS photo TEXT;
ALTER TABLE public.dash_dashes ADD COLUMN IF NOT EXISTS photo_seen_at TIMESTAMP WITH TIME ZONE;
CREATE INDEX IF NOT EXISTS dash_dashes_photo ON public.dash_dashes (photo) WHERE photo IS NOT NULL;

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('dash-photos', 'dash-photos', false, 1048576, ARRAY['image/webp','image/jpeg'])
ON CONFLICT (id) DO NOTHING;

DROP POLICY IF EXISTS "Senders upload their own Dash photos" ON storage.objects;
CREATE POLICY "Senders upload their own Dash photos" ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'dash-photos' AND (storage.foldername(name))[1] = auth.uid()::text);
DROP POLICY IF EXISTS "Senders delete their own Dash photos" ON storage.objects;
CREATE POLICY "Senders delete their own Dash photos" ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id = 'dash-photos' AND (storage.foldername(name))[1] = auth.uid()::text);
DROP POLICY IF EXISTS "Dash photos: the sender, or a friend who hasn't opened it yet" ON storage.objects;
CREATE POLICY "Dash photos: the sender, or a friend who hasn't opened it yet" ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'dash-photos' AND (
    (storage.foldername(name))[1] = auth.uid()::text
    OR EXISTS (SELECT 1 FROM public.dash_dashes d
               WHERE d.photo = storage.objects.name AND d.recipient = auth.uid() AND d.photo_seen_at IS NULL AND d.expires_at > now())));

-- the send function gains a photo: replace the old one (a second overload would make calls ambiguous)
DROP FUNCTION IF EXISTS public.dash_dash_send(uuid[], text, integer, integer, integer, text, text);
CREATE OR REPLACE FUNCTION public.dash_dash_send(p_to UUID[], p_body TEXT, p_minutes INTEGER, p_sessions INTEGER, p_live_left INTEGER, p_mood TEXT, p_tz TEXT, p_photo TEXT DEFAULT NULL)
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
  v_photo TEXT := NULLIF(btrim(coalesce(p_photo, '')), '');
BEGIN
  IF me IS NULL THEN RAISE EXCEPTION 'Not signed in'; END IF;
  IF p_to IS NULL OR cardinality(p_to) = 0 THEN RAISE EXCEPTION 'Pick a friend'; END IF;
  IF cardinality(p_to) > 20 THEN RAISE EXCEPTION 'Send to 20 friends at most'; END IF;
  IF v_photo IS NOT NULL THEN
    -- only a photo you uploaded yourself, to your own folder, that is really there
    IF v_photo !~ ('^' || me::text || '/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.(webp|jpg)$')
       OR NOT EXISTS (SELECT 1 FROM storage.objects o WHERE o.bucket_id = 'dash-photos' AND o.name = v_photo) THEN
      RAISE EXCEPTION 'That photo didn''t upload. Try again';
    END IF;
    IF EXISTS (SELECT 1 FROM public.dash_dashes d WHERE d.photo = v_photo AND d.created_at < now() - interval '10 minutes') THEN
      RAISE EXCEPTION 'That photo was already sent';
    END IF;
  END IF;
  body := left(body, 60);
  IF body = '' AND v_photo IS NOT NULL THEN body := '📷'; END IF;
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

    INSERT INTO public.dash_dashes (sender, recipient, body, minutes, sessions, live_left, mood, photo)
    VALUES (me, other, body, greatest(0, least(1440, coalesce(p_minutes, 0))), greatest(0, least(99, coalesce(p_sessions, 0))),
            greatest(0, least(600, coalesce(p_live_left, 0))), CASE WHEN p_mood IN ('focused','hyped','chill','tired','stressed') THEN p_mood END, v_photo)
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
      VALUES ('dash:' || dash_id, other, now(), 'dash', my_name || CASE WHEN v_photo IS NULL THEN ' sent you a Dash' ELSE ' sent you a photo Dash' END,
              CASE WHEN s.count > 0 THEN '🔥 ' || s.count || ' · ' ELSE '' END || CASE WHEN v_photo IS NOT NULL AND body = '📷' THEN '📷 Tap to open' ELSE body END,
              'dash-' || me, '/digital-dash#friends')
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

-- the inbox also says whether a Dash has a photo, and gives its path only while it can still be opened
DROP FUNCTION IF EXISTS public.dash_dash_inbox();
CREATE OR REPLACE FUNCTION public.dash_dash_inbox()
RETURNS TABLE (id UUID, sender UUID, name TEXT, body TEXT, minutes INTEGER, sessions INTEGER, live_left INTEGER, mood TEXT, created_at TIMESTAMP WITH TIME ZONE, opened_at TIMESTAMP WITH TIME ZONE,
               has_photo BOOLEAN, photo TEXT, photo_seen_at TIMESTAMP WITH TIME ZONE)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT d.id, d.sender, p.name, d.body, d.minutes, d.sessions, d.live_left, d.mood, d.created_at, d.opened_at,
         d.photo IS NOT NULL, CASE WHEN d.photo_seen_at IS NULL THEN d.photo END, d.photo_seen_at
  FROM public.dash_dashes d
  JOIN public.dash_profiles p ON p.user_id = d.sender
  JOIN public.dash_friends f ON f.a = least(d.sender, d.recipient) AND f.b = greatest(d.sender, d.recipient) AND f.status = 'accepted'
  WHERE d.recipient = auth.uid() AND d.expires_at > now()
  ORDER BY d.created_at DESC
  LIMIT 100;
$$;

-- a friend has opened the photo: it's gone for them (also marks the Dash opened)
CREATE OR REPLACE FUNCTION public.dash_dash_photo_seen(p_id UUID)
RETURNS VOID LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  UPDATE public.dash_dashes SET photo_seen_at = coalesce(photo_seen_at, now()), opened_at = coalesce(opened_at, now())
  WHERE id = p_id AND recipient = auth.uid() AND photo IS NOT NULL;
$$;

DO $$ DECLARE f TEXT; BEGIN
  FOREACH f IN ARRAY ARRAY['dash_dash_send(uuid[],text,integer,integer,integer,text,text,text)','dash_dash_inbox()','dash_dash_photo_seen(uuid)'] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION public.%s FROM PUBLIC, anon', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION public.%s TO authenticated', f);
  END LOOP;
END $$;
