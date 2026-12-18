আপনার প্রজেক্টের রুটে README_SETUP.md নামে একটি নতুন ফাইল তৈরি করুন এবং নিচের কনটেন্ট পেস্ট করুন। এটি বন্ধুর জন্য ধাপে ধাপে গাইড।

markdown
# KinderERP - Setup Guide for New School

## Prerequisites
- Supabase account (free plan works)
- Vercel account (free plan works)
- GitHub account
- Node.js 18+ installed locally

## Step 1: Create Supabase Project
1. Go to https://supabase.com/dashboard
2. Click "New Project"
3. Fill in:
   - Name: your-school-name
   - Database Password: (save securely — you'll need this)
   - Region: (choose nearest to your school)
4. Wait ~2 minutes for project to be ready

## Step 2: Run Schema
1. In Supabase Dashboard, go to **SQL Editor**
2. Click **New Query**
3. Open `schema_only.sql` from this repo
4. Copy entire content and paste into SQL Editor
5. Click **Run** (may take 30-60 seconds)
6. Verify: You should see all tables in **Table Editor**

## Step 3: Create Admin User
1. Go to **Authentication** → **Users**
2. Click **Add User** → **Create new user**
3. Email: admin@yourschool.com
4. Password: (strong password)
5. Auto-confirm: ✅ ON
6. Click **Create User**
7. Copy the User ID (UUID)

## Step 4: Set Admin Role
1. Go to **SQL Editor** → **New Query**
2. Run this (replace <USER_ID> and <EMAIL>):
   ```sql
   INSERT INTO public.profiles (id, email, full_name, role)
   VALUES ('<USER_ID>', '<EMAIL>', 'Admin', 'admin');
Verify: Check profiles table in Table Editor

Step 5: Create Storage Bucket
Go to Storage → New Bucket

Name: student-documents

Public: ✅ ON

File size limit: 5 MB

Click Create Bucket

Go to bucket → Policies → Add these 3 policies:

SELECT: true (public read)

INSERT: auth.role() = 'authenticated'

UPDATE: auth.role() = 'authenticated'

Step 6: Enable Realtime
Go to Database → Replication

Find fee_payments table

Toggle ON

Step 7: Enable Extensions
Go to Database → Extensions

Enable these if not already enabled:

uuid-ossp

pgcrypto

pg_cron

pg_stat_statements

Step 8: Setup Cron Jobs
Go to SQL Editor → New Query

Run this:

sql
SELECT cron.schedule('monthly-dues', '0 0 1 * *', $$SELECT public.generate_monthly_dues_for_all();$$);
SELECT cron.schedule('monthly-salary', '5 0 1 * *', $$SELECT public.generate_monthly_salary_balances();$$);
Step 9: Add Initial Master Data
Go to SQL Editor → New Query

Run this to add academic year 2026:

sql
INSERT INTO public.academic_years (year_name, name, start_date, end_date, is_current, is_active)
VALUES ('2026', '2026', '2026-01-01', '2026-12-31', true, true);
Add classes (adjust per your school):

sql
INSERT INTO public.classes (name, numeric_order) VALUES
  ('Play', 1), ('Nursery', 2), ('KG', 3), 
  ('1 (One)', 4), ('2 (Two)', 5), 
  ('3 (Three)', 6), ('4 (Four)', 7), ('5 (Five)', 8);
Add sections (adjust per class):

sql
-- First get class IDs: SELECT id, name FROM classes;
-- Then insert sections with class_id:
INSERT INTO public.sections (class_id, name, capacity) VALUES
  ('<class_id_1>', 'A', 40), ('<class_id_1>', 'B', 40),
  ('<class_id_2>', 'A', 40), ('<class_id_2>', 'B', 40);
Update school settings:

sql
-- First create the settings row if it doesn't exist
INSERT INTO public.school_settings (id) VALUES (1) ON CONFLICT (id) DO NOTHING;

-- Then update
UPDATE public.school_settings SET
  school_name = 'Your School Name',
  school_address = 'Your School Address',
  school_phone = '01XXXXXXXXX',
  school_email = 'info@yourschool.com'
WHERE id = 1;
Step 10: Deploy to Vercel
Fork this repo to your GitHub

Go to https://vercel.com → New Project

Import your forked repo

Add environment variables:

NEXT_PUBLIC_SUPABASE_URL = https://<your-ref>.supabase.co

NEXT_PUBLIC_SUPABASE_ANON_KEY = <your-anon-key> (from Supabase Settings → API)

SUPABASE_SERVICE_ROLE_KEY = <your-service-role-key>

Click Deploy

Wait ~3 minutes for build

Step 11: Verify
Open deployed URL

Login with admin email/password

Go to Dashboard → should load

Go to Settings → Year Closing → should show 4 tabs

Go to Fees → Fee Structure → create a fee structure

Go to Students → New Admission → test adding a student

Troubleshooting
"permission denied for table X"
Go to SQL Editor and run:

sql
GRANT ALL ON TABLE public.X TO service_role;
GRANT ALL ON TABLE public.X TO anon;
GRANT ALL ON TABLE public.X TO authenticated;
"function does not exist"
Re-run schema_only.sql — some functions may not have been created.

"Charts not loading"
Check browser console (F12) for errors.

Vercel build fails
Check the build logs in Vercel dashboard. Most common: missing environment variables.

Default Credentials
Email: admin@yourschool.com

Password: (the one you set in Step 3)

⚠️ IMPORTANT: Change the password after first login!

text

---

### 🎯 ধাপ ৩: Git-এ নতুন ব্রাঞ্চ তৈরি করুন

আপনার প্রজেক্ট ফোল্ডারে (VS Code টার্মিনালে) নিচের কমান্ডগুলো একে একে চালান:

```bash
cd E:\kindergarten-erp

# নিশ্চিত করুন .env.local ইত্যাদি gitignore-এ আছে
cat .gitignore | findstr ".env.local"

# template ব্রাঞ্চ তৈরি
git checkout -b template

# শুধু schema_only.sql এবং README_SETUP.md যোগ করুন
git add schema_only.sql README_SETUP.md

# Commit করুন
git commit -m "Add template schema and setup guide for new schools"

# Push করুন
git push origin template

# আবার main-এ ফিরে যান
git checkout main
🎯 ধাপ ৪: বন্ধুকে কী দেবেন
বন্ধুকে একটি মেসেজ পাঠান:

"আমি তোমাকে KinderERP-এর সম্পূর্ণ টেমপ্লেট দিচ্ছি। GitHub-এ আমার রিপোর template ব্রাঞ্চে README_SETUP.md নামে একটি গাইড আছে। সেটি অনুসরণ করলে ধাপে ধাপে সব সেটআপ হয়ে যাবে।

GitHub লিংক: https://github.com/YOUR_USERNAME/kindergarten-erp/tree/template

জরুরি: গাইডে বলা আছে কীভাবে:

নিজের Supabase প্রজেক্ট খুলবে

schema_only.sql রান করবে

Admin ইউজার তৈরি করবে

Vercel-এ ডিপ্লয় করবে

কোনো সমস্যা হলে আমাকে জানাবে।"

🎯 ধাপ ৫: বন্ধুকে দেওয়ার আগে চেকলিস্ট
আপনি নিশ্চিত করুন:

□ schema_only.sql ফাইল তৈরি হয়েছে (কোনো ডেটা নেই)
□ README_SETUP.md ফাইল তৈরি হয়েছে
□ template ব্রাঞ্চ GitHub-এ পুশ হয়েছে
□ template ব্রাঞ্চে শুধু schema_only.sql, README_SETUP.md, এবং সোর্স কোড আছে (কোনো .env নেই)
□ আপনার নিজের প্রজেক্ট main ব্রাঞ্চে অপরিবর্তিত আছে