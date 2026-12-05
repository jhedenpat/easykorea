# Hangul Path

A mobile-friendly web app for learning Korean and practising for the EPS-TOPIK exam.
It is a single page (`index.html`) plus a Supabase database for access codes and progress.

## What is in it
- 32 day-by-day lessons, starting with the full Hangul alphabet (40 letters), then everyday and workplace words
- Flashcard review: lesson words, Book 1 and Book 2 style vocabulary by unit, and extra verbs
- Mock exams: Written (reading), Listening, and a Full CBT exam with a timer, in the style of the real computer test
- Access codes: Standard user (time limited), VIP (no limit), and Admin
- Admin panel: create codes, see who is learning, revoke codes
- Progress and exam scores saved online

## Files
| File | What it is |
|---|---|
| `index.html` | The whole app. Open it in a browser or host it anywhere that serves static files |
| `supabase/schema.sql` | Database tables, security rules, and functions. Run it once in the Supabase SQL Editor |

## Set up
1. Create a Supabase project.
2. In **SQL Editor**, paste `supabase/schema.sql` and run it. It is safe to run twice.
3. In **Authentication > Sign In / Providers**, turn on **Allow anonymous sign-ins**.
4. In `index.html`, near the top, set `SB_URL` to your project URL and `SB_KEY` to your project's **publishable (anon) key**.
   Never put the secret or `service_role` key in this file.
5. Host `index.html` (Netlify, Cloudflare Pages, GitHub Pages, or any static host), or open it from your computer.
6. The schema adds two starter codes (one admin, one VIP). Their scrambled forms are in the SQL file.
   Sign in with the admin code, make new codes in the admin panel, then revoke the starter codes.

## How access works
- A code is checked on the server. The app never contains the codes themselves.
- Standard user codes give a number of hours. The time starts when the learner enters the code and keeps running even if the app is closed. The end time is stored in Supabase.
- Only an admin can create, list, or revoke codes. The database enforces this.
- Learners can only see and save their own progress.

## Credits and notes
- Exam pictures are line drawings from [OpenMoji](https://openmoji.org), licensed CC BY-SA 4.0. Keep the credit shown in the app.
- Bar charts, clocks, maps, and signs in the exams are drawn by the app.
- All lesson and exam questions are original.
- Choose and add a licence for your own code before sharing the repository publicly.
