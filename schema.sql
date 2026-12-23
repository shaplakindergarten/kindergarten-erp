--
-- PostgreSQL database dump
--

\restrict l5YgpXxZDWh8nFPNNPdaK8YVcKQLM3wyW8vJcRtjYKEwY7g9SQvobUh2jUReP9t

-- Dumped from database version 17.6
-- Dumped by pg_dump version 17.12 (Debian 17.12-1.pgdg13+1)

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: public; Type: SCHEMA; Schema: -; Owner: postgres
--

CREATE SCHEMA public;


ALTER SCHEMA public OWNER TO postgres;

--
-- Name: adjust_advance_on_new_dues(uuid, uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.adjust_advance_on_new_dues(p_student_id uuid, p_academic_year_id uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_advance_record RECORD;
    v_due_record RECORD;
    v_adjust_amount NUMERIC;
    v_total_adjusted NUMERIC := 0;
    v_result jsonb := '[]'::jsonb;
BEGIN
    -- Loop through pending carry forward for this student
    FOR v_advance_record IN
        SELECT *
        FROM public.student_fee_advance
        WHERE student_id = p_student_id
          AND status = 'pending'
          AND remaining_balance > 0
        ORDER BY created_at ASC
    LOOP
        -- Find matching due in new academic year (same category)
        FOR v_due_record IN
            SELECT *
            FROM public.student_fee_dues
            WHERE student_id = p_student_id
              AND academic_year_id = p_academic_year_id
              AND category_id = v_advance_record.category_id
              AND due_amount > 0
            ORDER BY month ASC, due_date ASC
        LOOP
            EXIT WHEN v_advance_record.remaining_balance <= 0.01;
            
            v_adjust_amount := LEAST(
                v_advance_record.remaining_balance, 
                v_due_record.due_amount
            );
            
            IF v_adjust_amount > 0 THEN
                -- Update due
                UPDATE public.student_fee_dues
                SET 
                    paid_amount = paid_amount + v_adjust_amount,
                    due_amount = GREATEST(0, due_amount - v_adjust_amount),
                    status = CASE 
                        WHEN due_amount - v_adjust_amount <= 0 THEN 'paid'
                        ELSE 'partial'
                    END,
                    updated_at = NOW()
                WHERE id = v_due_record.id;
                
                -- Update advance balance
                UPDATE public.student_fee_advance
                SET 
                    remaining_balance = remaining_balance - v_adjust_amount,
                    status = CASE 
                        WHEN remaining_balance - v_adjust_amount <= 0 THEN 'used'
                        ELSE 'pending'
                    END,
                    updated_at = NOW()
                WHERE id = v_advance_record.id;
                
                v_advance_record.remaining_balance := v_advance_record.remaining_balance - v_adjust_amount;
                v_total_adjusted := v_total_adjusted + v_adjust_amount;
                
                v_result := v_result || jsonb_build_object(
                    'category_id', v_advance_record.category_id,
                    'month', v_due_record.month,
                    'amount', v_adjust_amount
                );
            END IF;
        END LOOP;
    END LOOP;
    
    RETURN jsonb_build_object(
        'student_id', p_student_id,
        'academic_year_id', p_academic_year_id,
        'total_adjusted', v_total_adjusted,
        'details', v_result
    );
END;
$$;


ALTER FUNCTION public.adjust_advance_on_new_dues(p_student_id uuid, p_academic_year_id uuid) OWNER TO postgres;

--
-- Name: auto_assign_fee_structure_to_new_student(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.auto_assign_fee_structure_to_new_student() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_fee_structure_id uuid;
    v_academic_year_id uuid;
BEGIN
    -- ছাত্রের নিজস্ব শিক্ষাবর্ষ ব্যবহার করুন
    v_academic_year_id := NEW.academic_year_id;
    
    IF v_academic_year_id IS NULL THEN
        RAISE WARNING 'Student % has no academic_year_id, skipping auto-assign', NEW.id;
        RETURN NEW;
    END IF;

    -- সেই বছরের ক্লাসের ফি স্ট্রাকচার খুঁজুন
    SELECT id INTO v_fee_structure_id
    FROM public.fee_structures
    WHERE class_id = NEW.class_id
      AND academic_year_id = v_academic_year_id
      AND is_active = true
    LIMIT 1;

    IF v_fee_structure_id IS NULL THEN
        RAISE WARNING 'No fee structure found for class % in year %', 
            NEW.class_id, v_academic_year_id;
        RETURN NEW;
    END IF;

    -- Assignment তৈরি করুন
    INSERT INTO public.fee_student_assignments (
        student_id, fee_structure_id, academic_year_id,
        assigned_date, effective_from, effective_to,
        is_active, notes
    ) VALUES (
        NEW.id,
        v_fee_structure_id,
        v_academic_year_id,
        CURRENT_DATE,
        (SELECT start_date FROM public.academic_years WHERE id = v_academic_year_id),
        (SELECT end_date FROM public.academic_years WHERE id = v_academic_year_id),
        true,
        'Auto-assigned on student creation'
    )
    ON CONFLICT (student_id, academic_year_id) WHERE is_active = true 
    DO NOTHING;

    RETURN NEW;
EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'auto_assign_fee_structure failed for student %: %', NEW.id, SQLERRM;
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.auto_assign_fee_structure_to_new_student() OWNER TO postgres;

--
-- Name: auto_generate_dues_on_assignment(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.auto_generate_dues_on_assignment() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
DECLARE
    v_academic_year RECORD;
    v_result JSONB;
BEGIN
    SELECT * INTO v_academic_year 
    FROM public.academic_years 
    WHERE id = NEW.academic_year_id;
    
    IF v_academic_year IS NULL THEN
        RAISE WARNING 'Academic year % not found for student %', 
            NEW.academic_year_id, NEW.student_id;
        RETURN NEW;
    END IF;
    
    IF NEW.is_active = true THEN
        BEGIN
            v_result := public.generate_dues_from_structure(
                NEW.student_id,
                NEW.academic_year_id,
                TO_CHAR(CURRENT_DATE, 'YYYY-MM')
            );
            
            RAISE NOTICE '✅ Dues generated for student %: % entries', 
                NEW.student_id, v_result->>'processed_entries';
                
        EXCEPTION WHEN OTHERS THEN
            RAISE WARNING 'Dues generation failed for student %: %', 
                NEW.student_id, SQLERRM;
        END;
    END IF;
    
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.auto_generate_dues_on_assignment() OWNER TO postgres;

--
-- Name: auto_mark_student_leave_attendance(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.auto_mark_student_leave_attendance() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    -- যখন ছুটির আবেদন Approved হবে, তখন স্বয়ংক্রিয়ভাবে অ্যাটেনডেন্স টেবিলে 'leave' মার্ক হবে
    IF NEW.status = 'Approved' THEN
        INSERT INTO public.student_attendance (student_id, date, status, remarks, marked_via)
        VALUES (NEW.student_id, NEW.start_date, 'leave', 'Leave Approved by Admin', 'auto')
        ON CONFLICT (student_id, date) 
        DO UPDATE SET status = 'leave', remarks = 'Leave Approved by Admin';
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.auto_mark_student_leave_attendance() OWNER TO postgres;

--
-- Name: auto_update_expired_leaves(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.auto_update_expired_leaves() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    -- মেয়াদ উত্তীর্ণ Approved লিভ গুলো Expired করুন
    UPDATE public.leaves
    SET status = 'expired'
    WHERE status = 'approved' 
    AND end_date < CURRENT_DATE;
    
    -- যেসব স্টাফের কোনো Active লিভ নেই, তাদের Active করুন
    UPDATE public.staff
    SET status = 'active'
    WHERE status = 'on_leave'
    AND NOT EXISTS (
        SELECT 1 FROM public.leaves 
        WHERE staff_id = staff.id 
        AND status = 'approved'
        AND start_date <= CURRENT_DATE
        AND end_date >= CURRENT_DATE
    );
END;
$$;


ALTER FUNCTION public.auto_update_expired_leaves() OWNER TO postgres;

--
-- Name: auto_update_staff_status_on_leave(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.auto_update_staff_status_on_leave() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    -- যখন লিভ Approved হয়
    IF NEW.status = 'approved' AND OLD.status = 'pending' THEN
        -- স্টাফের status 'on_leave' আপডেট করুন
        UPDATE public.staff 
        SET status = 'on_leave',
            updated_at = NOW()
        WHERE id = NEW.staff_id;
    
    -- যখন লিভ Rejected হয়
    ELSIF NEW.status = 'rejected' AND OLD.status = 'pending' THEN
        -- স্টাফের status আবার 'active' করুন (যদি on_leave থাকে)
        UPDATE public.staff 
        SET status = 'active',
            updated_at = NOW()
        WHERE id = NEW.staff_id 
        AND status = 'on_leave';
    
    -- যখন লিভ শেষ হয়ে যায় (end_date < today)
    ELSIF NEW.status = 'approved' AND NEW.end_date < CURRENT_DATE THEN
        -- স্টাফের status 'active' করুন
        UPDATE public.staff 
        SET status = 'active',
            updated_at = NOW()
        WHERE id = NEW.staff_id 
        AND status = 'on_leave';
    END IF;
    
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.auto_update_staff_status_on_leave() OWNER TO postgres;

--
-- Name: auto_update_student_fee_structure(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.auto_update_student_fee_structure() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    IF NEW.is_active = true AND 
       NEW.effective_from <= CURRENT_DATE AND 
       (NEW.effective_to IS NULL OR NEW.effective_to >= CURRENT_DATE) THEN
        UPDATE public.students 
        SET current_fee_structure_id = NEW.fee_structure_id
        WHERE id = NEW.student_id;
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.auto_update_student_fee_structure() OWNER TO postgres;

--
-- Name: bulk_setup_salaries(uuid, date, uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.bulk_setup_salaries(p_salary_category_id uuid DEFAULT NULL::uuid, p_effective_from date DEFAULT CURRENT_DATE, p_created_by uuid DEFAULT NULL::uuid) RETURNS TABLE(total_processed integer, total_created integer, total_skipped integer, total_failed integer, errors jsonb)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_staff RECORD;
    v_category_id UUID;
    v_count_created INTEGER := 0;
    v_count_skipped INTEGER := 0;
    v_count_failed INTEGER := 0;
    v_errors JSONB := '[]'::JSONB;
    v_error_obj JSONB;
    v_category RECORD;
BEGIN
    FOR v_staff IN 
        SELECT s.id, s.salary_category_id, s.joining_date
        FROM staff s
        WHERE s.status != 'resigned'
    LOOP
        BEGIN
            IF EXISTS (
                SELECT 1 FROM staff_salaries 
                WHERE staff_id = v_staff.id AND is_current = true
            ) THEN
                v_count_skipped := v_count_skipped + 1;
                CONTINUE;
            END IF;
            
            IF p_salary_category_id IS NOT NULL THEN
                v_category_id := p_salary_category_id;
            ELSE
                v_category_id := v_staff.salary_category_id;
            END IF;
            
            IF v_category_id IS NULL THEN
                v_count_failed := v_count_failed + 1;
                v_error_obj = JSONB_BUILD_OBJECT(
                    'staff_id', v_staff.id,
                    'error', 'No salary category assigned'
                );
                v_errors := v_errors || v_error_obj;
                CONTINUE;
            END IF;
            
            SELECT * INTO v_category
            FROM salary_categories
            WHERE id = v_category_id;
            
            IF v_category IS NULL THEN
                v_count_failed := v_count_failed + 1;
                v_error_obj = JSONB_BUILD_OBJECT(
                    'staff_id', v_staff.id,
                    'error', 'Category not found'
                );
                v_errors := v_errors || v_error_obj;
                CONTINUE;
            END IF;
            
            INSERT INTO staff_salaries (
                staff_id,
                salary_category_id,
                basic,
                hra,
                da,
                allowances,
                other_deductions,
                effective_from,
                created_by,
                is_current,
                version
            ) VALUES (
                v_staff.id,
                v_category_id,
                COALESCE(v_category.basic, 0),
                COALESCE(v_category.hra, 0),
                COALESCE(v_category.da, 0),
                COALESCE(v_category.allowances, 0),
                COALESCE(v_category.deductions, 0),
                p_effective_from,
                p_created_by,
                true,
                1
            );
            
            v_count_created := v_count_created + 1;
            
        EXCEPTION WHEN OTHERS THEN
            v_count_failed := v_count_failed + 1;
            v_error_obj = JSONB_BUILD_OBJECT(
                'staff_id', v_staff.id,
                'error', SQLERRM
            );
            v_errors := v_errors || v_error_obj;
        END;
    END LOOP;
    
    RETURN QUERY SELECT 
        v_count_created + v_count_skipped + v_count_failed AS total_processed,
        v_count_created AS total_created,
        v_count_skipped AS total_skipped,
        v_count_failed AS total_failed,
        v_errors AS errors;
END;
$$;


ALTER FUNCTION public.bulk_setup_salaries(p_salary_category_id uuid, p_effective_from date, p_created_by uuid) OWNER TO postgres;

--
-- Name: bulk_upload_students(jsonb, uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.bulk_upload_students(students_data jsonb, user_id uuid DEFAULT NULL::uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    AS $_$
DECLARE
  v_student JSONB;
  v_class_id UUID;
  v_section_id UUID;
  v_student_id TEXT;
  v_serial INTEGER;
  v_class_prefix TEXT;
  v_year_prefix TEXT;
  v_current_year_id UUID;
  v_errors TEXT[] := '{}';
  v_success_count INTEGER := 0;
  v_failed_count INTEGER := 0;
  v_counter INTEGER := 0;
  v_class_map JSONB;
  v_section_map JSONB;
BEGIN
  -- ── Academic year (id + 4-digit prefix) ──
  SELECT
    ay.id,
    COALESCE(
      SUBSTRING(ay.year_name FROM '^\d{4}'),
      EXTRACT(YEAR FROM ay.start_date)::TEXT
    )
  INTO v_current_year_id, v_year_prefix
  FROM academic_years ay
  WHERE ay.is_current = true
  LIMIT 1;

  IF v_current_year_id IS NULL OR v_year_prefix IS NULL THEN
    RAISE EXCEPTION 'No current academic year found — cannot generate student_id';
  END IF;

  -- ── Class / section maps ──
  SELECT JSONB_OBJECT_AGG(LOWER(c.name), c.id)
  INTO v_class_map
  FROM classes c;

  SELECT JSONB_OBJECT_AGG(LOWER(s.name) || '_' || c.id::TEXT, s.id)
  INTO v_section_map
  FROM sections s
  JOIN classes c ON c.id = s.class_id;

  FOR v_student IN SELECT * FROM jsonb_array_elements(students_data)
  LOOP
    v_counter := v_counter + 1;

    BEGIN
      -- Class lookup
      v_class_id := (v_class_map ->> LOWER(COALESCE(v_student ->> 'class_name', '')))::UUID;
      IF v_class_id IS NULL THEN
        RAISE EXCEPTION 'Class "%" not found', COALESCE(v_student ->> 'class_name', '(empty)');
      END IF;

      -- Section lookup
      v_section_id := (v_section_map ->> (
        LOWER(COALESCE(v_student ->> 'section_name', '')) || '_' || v_class_id::TEXT
      ))::UUID;
      IF v_section_id IS NULL THEN
        RAISE EXCEPTION 'Section "%" not found in class "%"',
          COALESCE(v_student ->> 'section_name', '(empty)'),
          COALESCE(v_student ->> 'class_name', '(empty)');
      END IF;

      -- Duplicate check
      IF EXISTS (
        SELECT 1 FROM students
        WHERE LOWER(name) = LOWER(v_student ->> 'name')
          AND LOWER(father_name) = LOWER(v_student ->> 'father_name')
          AND LOWER(mother_name) = LOWER(v_student ->> 'mother_name')
      ) THEN
        RAISE EXCEPTION 'Duplicate student: %', v_student ->> 'name';
      END IF;

      -- Class prefix (first uppercase character)
      v_class_prefix := UPPER(LEFT(COALESCE(v_student ->> 'class_name', 'X'), 1));

      -- Next serial for {year}-{class}- prefix
      SELECT COALESCE(
        MAX(CAST(SUBSTRING(student_id FROM '(\d+)$') AS INTEGER)), 0
      ) + 1
      INTO v_serial
      FROM students
      WHERE student_id LIKE (v_year_prefix || '-' || v_class_prefix || '-%');

      -- Final student_id
      v_student_id := v_year_prefix || '-' || v_class_prefix || '-' ||
                      LPAD(v_serial::TEXT, 3, '0');

      -- Insert
      INSERT INTO students (
        organization_id, user_id,
        student_id,
        name, name_bn,
        father_name, father_name_bn,
        mother_name, mother_name_bn,
        dob, birth_cert_no, blood_group, particular_disease,
        gender, contact,
        village, post_office, police_station, district,
        class_id, section_id, class_roll,
        academic_year_id, admission_date,
        fathers_contact, mothers_contact,
        email, whatsapp,
        father_nid_no, mother_nid_no,
        status
      ) VALUES (
        NULL, user_id,
        v_student_id,
        v_student ->> 'name', NULLIF(v_student ->> 'name_bn', ''),
        v_student ->> 'father_name', NULLIF(v_student ->> 'father_name_bn', ''),
        v_student ->> 'mother_name', NULLIF(v_student ->> 'mother_name_bn', ''),
        (v_student ->> 'dob')::DATE,
        NULLIF(v_student ->> 'birth_cert_no', ''),
        NULLIF(v_student ->> 'blood_group', ''),
        NULLIF(v_student ->> 'particular_disease', ''),
        v_student ->> 'gender',
        v_student ->> 'contact',
        NULLIF(v_student ->> 'village', ''),
        NULLIF(v_student ->> 'post_office', ''),
        NULLIF(v_student ->> 'police_station', ''),
        NULLIF(v_student ->> 'district', ''),
        v_class_id, v_section_id,
        NULLIF(v_student ->> 'class_roll', ''),
        v_current_year_id, CURRENT_DATE,
        NULLIF(v_student ->> 'fathers_contact', ''),
        NULLIF(v_student ->> 'mothers_contact', ''),
        NULLIF(v_student ->> 'email', ''),
        NULLIF(v_student ->> 'whatsapp', ''),
        NULLIF(v_student ->> 'father_nid_no', ''),
        NULLIF(v_student ->> 'mother_nid_no', ''),
        'active'
      );

      v_success_count := v_success_count + 1;

    EXCEPTION WHEN OTHERS THEN
      v_errors := array_append(
        v_errors,
        'Row ' || (v_counter + 1) || ': ' || SQLERRM
      );
      v_failed_count := v_failed_count + 1;
    END;
  END LOOP;

  RETURN jsonb_build_object(
    'success', v_success_count > 0,
    'total', v_success_count + v_failed_count,
    'imported', v_success_count,
    'failed', v_failed_count,
    'errors', to_jsonb(v_errors),
    'message', CASE
      WHEN v_success_count > 0 AND v_failed_count = 0 THEN
        v_success_count || ' students imported (prefix: ' || v_year_prefix || ')'
      WHEN v_success_count > 0 AND v_failed_count > 0 THEN
        v_success_count || ' imported, ' || v_failed_count || ' failed'
      ELSE
        'Import failed'
    END
  );
END;
$_$;


ALTER FUNCTION public.bulk_upload_students(students_data jsonb, user_id uuid) OWNER TO postgres;

--
-- Name: calculate_late_fine(uuid, uuid, text, date, numeric); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.calculate_late_fine(p_student_id uuid, p_category_id uuid, p_month text, p_due_date date, p_due_amount numeric) RETURNS numeric
    LANGUAGE plpgsql STABLE
    AS $$
DECLARE
    v_days_overdue INT;
    v_fine_amount NUMERIC := 0;
    v_fine_rule RECORD;
    v_today DATE := CURRENT_DATE;
BEGIN
    -- Calculate days overdue
    v_days_overdue := (v_today - p_due_date);
    
    IF v_days_overdue <= 0 THEN
        RETURN 0;
    END IF;
    
    -- Find applicable fine rule
    SELECT * INTO v_fine_rule
    FROM public.fine_rules
    WHERE is_active = TRUE
        AND days_delay <= v_days_overdue
    ORDER BY days_delay DESC
    LIMIT 1;
    
    IF v_fine_rule IS NOT NULL THEN
        IF v_fine_rule.fine_type = 'percentage' THEN
            v_fine_amount := (p_due_amount * v_fine_rule.fine_value) / 100;
        ELSE
            v_fine_amount := v_fine_rule.fine_value;
        END IF;
        
        -- Apply max fine if set
        IF v_fine_rule.max_fine IS NOT NULL AND v_fine_amount > v_fine_rule.max_fine THEN
            v_fine_amount := v_fine_rule.max_fine;
        END IF;
    END IF;
    
    RETURN ROUND(v_fine_amount, 2);
END;
$$;


ALTER FUNCTION public.calculate_late_fine(p_student_id uuid, p_category_id uuid, p_month text, p_due_date date, p_due_amount numeric) OWNER TO postgres;

--
-- Name: calculate_monthly_fee_due(uuid, uuid, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.calculate_monthly_fee_due(p_student_id uuid, p_academic_year_id uuid, p_target_month text) RETURNS TABLE(month text, total_expected numeric, total_paid numeric, total_due numeric, is_advance boolean)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_target_date DATE;
    v_target_month INT;
    v_target_year INT;
    v_structure_id UUID;
    v_fee_total NUMERIC := 0;
    v_total_expected NUMERIC := 0;
    v_total_paid NUMERIC := 0;
    v_total_due NUMERIC := 0;
    v_is_advance BOOLEAN := FALSE;
    v_current_month INT := EXTRACT(MONTH FROM CURRENT_DATE);
    v_current_year INT := EXTRACT(YEAR FROM CURRENT_DATE);
    v_category RECORD;
    v_allocated_so_far NUMERIC := 0;
    v_category_expected NUMERIC := 0;
    v_category_paid NUMERIC := 0;
    v_category_due NUMERIC := 0;
BEGIN
    -- Parse target month
    v_target_month := SPLIT_PART(p_target_month, '-', 2)::INT;
    v_target_year := SPLIT_PART(p_target_month, '-', 1)::INT;
    v_target_date := (v_target_year || '-' || LPAD(v_target_month::TEXT, 2, '0') || '-01')::DATE;
    
    -- Check if this month is advance (future month)
    IF (v_target_year > v_current_year) OR (v_target_year = v_current_year AND v_target_month > v_current_month) THEN
        v_is_advance := TRUE;
    END IF;
    
    -- Get student's active fee structure
    SELECT fee_structure_id INTO v_structure_id
    FROM public.fee_student_assignments
    WHERE student_id = p_student_id
        AND academic_year_id = p_academic_year_id
        AND is_active = TRUE
        AND effective_from <= v_target_date
        AND (effective_to IS NULL OR effective_to >= v_target_date)
    LIMIT 1;
    
    IF v_structure_id IS NULL THEN
        RAISE NOTICE 'No active fee structure found for student % in month %', p_student_id, p_target_month;
        RETURN;
    END IF;
    
    -- Loop through categories and calculate expected amount for this month
    FOR v_category IN
        SELECT 
            fsi.category_id,
            fc.name,
            fc.frequency,
            fc.custom_schedule,
            fsi.amount,
            fc.due_day,
            fc.grace_days
        FROM public.fee_structure_items fsi
        JOIN public.fee_categories fc ON fc.id = fsi.category_id
        WHERE fsi.fee_structure_id = v_structure_id
            AND fc.is_active = TRUE
    LOOP
        -- Check if category applies to this month
        IF v_category.frequency = 'monthly' THEN
            v_category_expected := v_category.amount;
        ELSIF v_category.frequency = 'custom' THEN
            -- Check if month is in custom schedule
            IF EXISTS (
                SELECT 1 
                FROM jsonb_array_elements_text(v_category.custom_schedule->'months') m
                WHERE m::INT = v_target_month
            ) THEN
                v_category_expected := v_category.amount;
            ELSE
                v_category_expected := 0;
            END IF;
        ELSIF v_category.frequency = 'one_time' THEN
            -- One time fee: only if this is the first occurrence or specific month
            -- For simplicity, we check if there's already a record for this category
            IF NOT EXISTS (
                SELECT 1 FROM public.student_fee_dues
                WHERE student_id = p_student_id
                    AND category_id = v_category.category_id
                    AND academic_year_id = p_academic_year_id
            ) THEN
                v_category_expected := v_category.amount;
            ELSE
                v_category_expected := 0;
            END IF;
        ELSIF v_category.frequency = 'yearly' THEN
            -- Yearly fee: only in first month of academic year
            -- For simplicity, we check if month is January or academic year start
            IF v_target_month = 1 OR v_target_month = EXTRACT(MONTH FROM (SELECT start_date FROM academic_years WHERE id = p_academic_year_id)) THEN
                v_category_expected := v_category.amount;
            ELSE
                v_category_expected := 0;
            END IF;
        ELSIF v_category.frequency = 'quarterly' THEN
            -- Quarterly: months 1,4,7,10
            IF v_target_month IN (1,4,7,10) THEN
                v_category_expected := v_category.amount;
            ELSE
                v_category_expected := 0;
            END IF;
        ELSE
            v_category_expected := 0;
        END IF;
        
        -- Skip if no expected amount
        IF v_category_expected = 0 THEN
            CONTINUE;
        END IF;
        
        -- Get total paid for this category up to target month
        SELECT COALESCE(SUM(pa.amount), 0) INTO v_category_paid
        FROM public.payment_allocations pa
        JOIN public.fee_payments fp ON fp.id = pa.payment_id
        WHERE fp.student_id = p_student_id
            AND pa.category_id = v_category.category_id
            AND pa.month <= p_target_month
            AND fp.status != 'cancelled';
        
        -- Calculate due
        v_category_due := GREATEST(0, v_category_expected - v_category_paid);
        
        -- Insert or update student_fee_dues
        INSERT INTO public.student_fee_dues (
            student_id,
            category_id,
            academic_year_id,
            month,
            expected_amount,
            paid_amount,
            due_amount,
            due_date,
            is_advance,
            status,
            created_at,
            updated_at
        ) VALUES (
            p_student_id,
            v_category.category_id,
            p_academic_year_id,
            p_target_month,
            v_category_expected,
            v_category_paid,
            v_category_due,
            v_target_date + (v_category.due_day - 1)::INT,
            v_is_advance,
            CASE 
                WHEN v_category_due <= 0 THEN 'paid'
                WHEN v_category_paid > 0 THEN 'partial'
                ELSE 'pending'
            END,
            NOW(),
            NOW()
        )
        ON CONFLICT (student_id, category_id, month, academic_year_id) DO UPDATE SET
            expected_amount = EXCLUDED.expected_amount,
            paid_amount = EXCLUDED.paid_amount,
            due_amount = EXCLUDED.due_amount,
            due_date = EXCLUDED.due_date,
            is_advance = EXCLUDED.is_advance,
            status = EXCLUDED.status,
            updated_at = NOW();
        
        -- Accumulate totals
        v_total_expected := v_total_expected + v_category_expected;
        v_total_paid := v_total_paid + v_category_paid;
        v_total_due := v_total_due + v_category_due;
    END LOOP;
    
    -- Return summary
    RETURN QUERY SELECT 
        p_target_month,
        v_total_expected,
        v_total_paid,
        v_total_due,
        v_is_advance;
END;
$$;


ALTER FUNCTION public.calculate_monthly_fee_due(p_student_id uuid, p_academic_year_id uuid, p_target_month text) OWNER TO postgres;

--
-- Name: calculate_positions(uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.calculate_positions(p_term_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    -- Class rank (only passed students - using result_status and gpa)
    WITH ranked AS (
        SELECT 
            cr.id,
            ROW_NUMBER() OVER (PARTITION BY s.class_id ORDER BY cr.gpa DESC, cr.total_marks_obtained DESC) as rank
        FROM compiled_results cr
        JOIN students s ON s.id = cr.student_id
        WHERE cr.term_id = p_term_id
          AND cr.gpa >= 1.0  -- Consider GPA >= 1 as passed
          AND cr.result_status IN ('generated', 'published')
    )
    UPDATE compiled_results cr
    SET class_rank = r.rank
    FROM ranked r
    WHERE cr.id = r.id;
    
    -- Section rank
    WITH ranked AS (
        SELECT 
            cr.id,
            ROW_NUMBER() OVER (PARTITION BY s.section_id ORDER BY cr.gpa DESC, cr.total_marks_obtained DESC) as rank
        FROM compiled_results cr
        JOIN students s ON s.id = cr.student_id
        WHERE cr.term_id = p_term_id
          AND cr.gpa >= 1.0
          AND cr.result_status IN ('generated', 'published')
          AND s.section_id IS NOT NULL
    )
    UPDATE compiled_results cr
    SET section_rank = r.rank
    FROM ranked r
    WHERE cr.id = r.id;
    
    -- Merit position (overall)
    WITH ranked AS (
        SELECT 
            id,
            ROW_NUMBER() OVER (ORDER BY gpa DESC, total_marks_obtained DESC) as pos
        FROM compiled_results
        WHERE term_id = p_term_id
          AND gpa >= 1.0
          AND result_status IN ('generated', 'published')
    )
    UPDATE compiled_results cr
    SET merit_position = r.pos
    FROM ranked r
    WHERE cr.id = r.id;
END;
$$;


ALTER FUNCTION public.calculate_positions(p_term_id uuid) OWNER TO postgres;

--
-- Name: calculate_staff_salary(uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.calculate_staff_salary(p_staff_id uuid) RETURNS TABLE(basic_salary numeric, house_rent numeric, medical_allowance numeric, conveyance_allowance numeric, other_allowances numeric, total_allowances numeric, total_deductions numeric, net_salary numeric)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
  v_basic NUMERIC := 0;
  v_hr NUMERIC := 0;
  v_med NUMERIC := 0;
  v_conv NUMERIC := 0;
  v_other NUMERIC := 0;
  v_ded NUMERIC := 0;
  v_total_allow NUMERIC := 0;
  v_net NUMERIC := 0;
BEGIN
  -- Primary: use staff_salaries
  SELECT 
    COALESCE(ss.basic, 0),
    COALESCE(ss.hra, 0),
    COALESCE(ss.allowances, 0),
    0,
    COALESCE(ss.personal_allowance, 0) + COALESCE(ss.special_allowance, 0),
    COALESCE(ss.other_deductions, 0)
  INTO v_basic, v_hr, v_med, v_conv, v_other, v_ded
  FROM public.staff_salaries ss
  WHERE ss.staff_id = p_staff_id AND ss.is_current = true
  LIMIT 1;

  -- Fallback: salary_categories
  IF v_basic = 0 THEN
    SELECT 
      COALESCE(sc.basic, 0),
      COALESCE(sc.hra, 0),
      COALESCE(sc.da, 0),
      0,
      COALESCE(sc.allowances, 0),
      COALESCE(sc.deductions, 0)
    INTO v_basic, v_hr, v_med, v_conv, v_other, v_ded
    FROM public.staff st
    LEFT JOIN public.salary_categories sc ON sc.id = st.salary_category_id
    WHERE st.id = p_staff_id
    LIMIT 1;
  END IF;

  v_total_allow := v_hr + v_med + v_conv + v_other;
  v_net := (v_basic + v_total_allow) - v_ded;

  RETURN QUERY SELECT 
    v_basic, v_hr, v_med, v_conv, v_other, v_total_allow, v_ded, GREATEST(v_net, 0);
END;
$$;


ALTER FUNCTION public.calculate_staff_salary(p_staff_id uuid) OWNER TO postgres;

--
-- Name: calculate_staff_salary(uuid, date); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.calculate_staff_salary(p_staff_id uuid, p_date date DEFAULT CURRENT_DATE) RETURNS TABLE(total numeric, components jsonb)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
  v_salary RECORD;
  v_components JSONB;
BEGIN
  SELECT * INTO v_salary
  FROM staff_salaries
  WHERE staff_id = p_staff_id
    AND effective_from <= p_date
    AND (effective_to IS NULL OR effective_to >= p_date)
  ORDER BY effective_from DESC
  LIMIT 1;

  IF v_salary IS NULL THEN
    SELECT 
      sc.basic, sc.hra, sc.da, sc.allowances,
      0 AS personal_allowance, 0 AS special_allowance,
      sc.deductions AS other_deductions,
      COALESCE(sc.basic, 0) + COALESCE(sc.hra, 0) + COALESCE(sc.da, 0) + 
      COALESCE(sc.allowances, 0) - COALESCE(sc.deductions, 0) AS total_salary
    INTO v_salary
    FROM staff s
    LEFT JOIN salary_categories sc ON sc.id = s.salary_category_id
    WHERE s.id = p_staff_id;

    IF v_salary IS NULL THEN
      RETURN QUERY SELECT 0::DECIMAL, '{}'::JSONB;
      RETURN;
    END IF;
  END IF;

  v_components = JSONB_BUILD_OBJECT(
    'basic', COALESCE(v_salary.basic, 0),
    'hra', COALESCE(v_salary.hra, 0),
    'da', COALESCE(v_salary.da, 0),
    'allowances', COALESCE(v_salary.allowances, 0),
    'personal_allowance', COALESCE(v_salary.personal_allowance, 0),
    'special_allowance', COALESCE(v_salary.special_allowance, 0),
    'other_deductions', COALESCE(v_salary.other_deductions, 0)
  );

  RETURN QUERY SELECT 
    COALESCE(v_salary.total_salary, 0) AS total,
    v_components;
END;
$$;


ALTER FUNCTION public.calculate_staff_salary(p_staff_id uuid, p_date date) OWNER TO postgres;

--
-- Name: calculate_staff_salary(uuid, integer, integer); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.calculate_staff_salary(p_staff_id uuid, p_month integer, p_year integer) RETURNS TABLE(basic_salary numeric, house_rent numeric, medical_allowance numeric, conveyance numeric, total_allowance numeric, total_deduction numeric, net_salary numeric, joining_date date, resign_date date, days_in_month integer, days_worked integer, is_pro_rata boolean, is_blocked boolean, block_reason text)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
  v_basic NUMERIC := 0;
  v_hr NUMERIC := 0;
  v_med NUMERIC := 0;
  v_conv NUMERIC := 0;
  v_tot_allow NUMERIC := 0;
  v_tot_ded NUMERIC := 0;
  v_net NUMERIC := 0;
  v_join_date date;
  v_resign date;
  v_month_start date;
  v_month_end date;
  v_days_in_month integer;
  v_days_worked integer := 0;
  v_effective_start date;
  v_effective_end date;
  v_is_pro_rata boolean := false;
  v_is_blocked boolean := false;
  v_block_reason text := null;
  v_ratio numeric;
BEGIN
  -- STEP 1: Salary components
  SELECT 
    COALESCE(ss.basic, 0),
    COALESCE(ss.hra, 0),
    COALESCE(ss.allowances, 0),
    COALESCE(ss.other_deductions, 0)
  INTO v_basic, v_hr, v_med, v_tot_ded
  FROM public.staff st
  LEFT JOIN public.staff_salaries ss ON ss.staff_id = st.id AND ss.is_current = TRUE
  WHERE st.id = p_staff_id
  LIMIT 1;

  IF v_basic = 0 THEN
    SELECT 
      COALESCE(sc.basic, 0),
      COALESCE(sc.hra, 0),
      COALESCE(sc.allowances, 0),
      COALESCE(sc.deductions, 0)
    INTO v_basic, v_hr, v_med, v_tot_ded
    FROM public.staff st
    LEFT JOIN public.salary_categories sc ON sc.id = st.salary_category_id
    WHERE st.id = p_staff_id
    LIMIT 1;
  END IF;

  v_tot_allow := v_hr + v_med;
  v_net := (v_basic + v_tot_allow) - v_tot_ded;

  -- STEP 2: Get joining/resign dates — ✅ FIX: table alias `s`
  SELECT 
    s.joining_date, 
    s.resign_date
  INTO v_join_date, v_resign
  FROM public.staff s
  WHERE s.id = p_staff_id;

  -- STEP 3: Month boundaries
  v_month_start := make_date(p_year, p_month, 1);
  v_month_end := (v_month_start + INTERVAL '1 month' - INTERVAL '1 day')::date;
  v_days_in_month := EXTRACT(DAY FROM v_month_end)::integer;

  -- STEP 4: Business rule validation
  IF v_join_date IS NULL THEN
    v_is_blocked := true;
    v_block_reason := 'joining_date_not_set';
  ELSIF v_month_end < v_join_date THEN
    v_is_blocked := true;
    v_block_reason := 'month_before_joining';
  END IF;

  IF NOT v_is_blocked 
     AND v_resign IS NOT NULL 
     AND v_month_start > v_resign THEN
    v_is_blocked := true;
    v_block_reason := 'month_after_resign';
  END IF;

  IF v_is_blocked THEN
    RETURN QUERY SELECT 
      0::numeric, 0::numeric, 0::numeric, 0::numeric,
      0::numeric, 0::numeric, 0::numeric,
      v_join_date, v_resign,
      v_days_in_month, 0,
      false, true, v_block_reason;
    RETURN;
  END IF;

  -- STEP 5: Pro-rata
  v_effective_start := v_month_start;
  v_effective_end := v_month_end;

  IF v_join_date > v_month_start THEN
    v_effective_start := v_join_date;
    v_is_pro_rata := true;
  END IF;

  IF v_resign IS NOT NULL AND v_resign < v_month_end THEN
    v_effective_end := v_resign;
    v_is_pro_rata := true;
  END IF;

  v_days_worked := (v_effective_end - v_effective_start)::integer + 1;
  IF v_days_worked < 0 THEN v_days_worked := 0; END IF;

  IF v_is_pro_rata AND v_days_worked < v_days_in_month THEN
    v_ratio := v_days_worked::numeric / v_days_in_month::numeric;
    v_basic := ROUND(v_basic * v_ratio, 2);
    v_hr := ROUND(v_hr * v_ratio, 2);
    v_med := ROUND(v_med * v_ratio, 2);
    v_conv := 0;
    v_tot_allow := ROUND(v_tot_allow * v_ratio, 2);
    v_tot_ded := ROUND(v_tot_ded * v_ratio, 2);
    v_net := ROUND(v_net * v_ratio, 2);
  END IF;

  -- STEP 6: Return
  RETURN QUERY SELECT 
    v_basic, v_hr, v_med, v_conv, v_tot_allow, v_tot_ded,
    GREATEST(v_net, 0),
    v_join_date, v_resign,
    v_days_in_month, v_days_worked,
    v_is_pro_rata, false, null::text;
END;
$$;


ALTER FUNCTION public.calculate_staff_salary(p_staff_id uuid, p_month integer, p_year integer) OWNER TO postgres;

--
-- Name: carry_forward_due(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.carry_forward_due() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_current_academic_year RECORD;
    v_next_academic_year RECORD;
    v_student RECORD;
    v_due_amount NUMERIC;
BEGIN
    -- বর্তমান শিক্ষাবর্ষ বের করা
    SELECT * INTO v_current_academic_year
    FROM public.academic_years
    WHERE is_current = true
    LIMIT 1;
    
    IF v_current_academic_year IS NULL THEN
        RAISE EXCEPTION 'কোনো বর্তমান শিক্ষাবর্ষ খুঁজে পাওয়া যায়নি!';
    END IF;
    
    -- পরবর্তী শিক্ষাবর্ষ বের করা (যার start_date বর্তমানের end_date এর পরে)
    SELECT * INTO v_next_academic_year
    FROM public.academic_years
    WHERE start_date > v_current_academic_year.end_date
    ORDER BY start_date ASC
    LIMIT 1;
    
    IF v_next_academic_year IS NULL THEN
        RAISE NOTICE 'পরবর্তী শিক্ষাবর্ষ খুঁজে পাওয়া যায়নি!';
        RETURN;
    END IF;
    
    -- প্রতিটি সক্রিয় শিক্ষার্থীর জন্য বকেয়া ক্যারি ফরওয়ার্ড করা
    FOR v_student IN
        SELECT DISTINCT ft.student_id, 
               COALESCE(SUM(ft.due_amount), 0) AS total_due
        FROM public.fee_transactions ft
        JOIN public.fee_student_assignments fsa 
            ON fsa.student_id = ft.student_id 
            AND fsa.academic_year_id = v_current_academic_year.id
            AND fsa.is_active = true
        WHERE ft.due_amount > 0
          AND ft.status != 'cancelled'
        GROUP BY ft.student_id
        HAVING COALESCE(SUM(ft.due_amount), 0) > 0
    LOOP
        v_due_amount := v_student.total_due;
        
        -- পরবর্তী শিক্ষাবর্ষের জন্য একটি বিশেষ ইনভয়েস তৈরি করা (বকেয়া হিসেবে)
        INSERT INTO public.fee_invoices (
            student_id,
            academic_year_id,
            month,
            amount,
            discount_amount,
            fine_amount,
            total,
            paid_amount,
            due_amount,
            status,
            due_date,
            created_at,
            updated_at
        ) VALUES (
            v_student.student_id,
            v_next_academic_year.id,
            0,  -- 0 মানে বকেয়া ক্যারি ফরওয়ার্ড
            v_due_amount,
            0,
            0,
            v_due_amount,
            0,
            v_due_amount,
            'pending',
            v_next_academic_year.start_date + INTERVAL '15 days',
            NOW(),
            NOW()
        );
        
        -- লগ এন্ট্রি (ঐচ্ছিক)
        INSERT INTO public.migration_log (
            migration_name,
            status,
            details
        ) VALUES (
            'carry_forward_due',
            'success',
            format('Student %s: Due %s carried forward from %s to %s', 
                   v_student.student_id, v_due_amount, 
                   v_current_academic_year.year_name, 
                   v_next_academic_year.year_name)
        );
    END LOOP;
    
    RAISE NOTICE 'বকেয়া ক্যারি ফরওয়ার্ড সম্পন্ন হয়েছে!';
END;
$$;


ALTER FUNCTION public.carry_forward_due() OWNER TO postgres;

--
-- Name: cleanup_dues_on_structure_delete(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.cleanup_dues_on_structure_delete() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    -- স্ট্রাকচার ডিলিট হলে সংশ্লিষ্ট অ্যাসাইনমেন্টের বকেয়া ডিলিট করুন
    DELETE FROM public.student_fee_dues
    WHERE student_id IN (
        SELECT student_id FROM public.fee_student_assignments 
        WHERE fee_structure_id = OLD.id
    )
    AND academic_year_id = OLD.academic_year_id
    AND status != 'paid';  -- paid বকেয়া ডিলিট করবেন না (আইনি কারণ)
    
    -- অ্যাসাইনমেন্ট নিষ্ক্রিয় করুন
    UPDATE public.fee_student_assignments
    SET is_active = false, effective_to = CURRENT_DATE, updated_at = NOW()
    WHERE fee_structure_id = OLD.id AND is_active = true;
    
    RETURN OLD;
END;
$$;


ALTER FUNCTION public.cleanup_dues_on_structure_delete() OWNER TO postgres;

--
-- Name: cleanup_dues_on_structure_update(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.cleanup_dues_on_structure_update() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    -- শুধুমাত্র গুরুত্বপূর্ণ ফিল্ড পরিবর্তন হলে (যেমন is_active বা amounts)
    IF (OLD.is_active IS DISTINCT FROM NEW.is_active) OR 
       (OLD.academic_year_id IS DISTINCT FROM NEW.academic_year_id) THEN
        
        -- পুরোনো pending/partial বকেয়া ডিলিট করুন
        DELETE FROM public.student_fee_dues
        WHERE student_id IN (
            SELECT student_id FROM public.fee_student_assignments 
            WHERE fee_structure_id = OLD.id
        )
        AND academic_year_id = OLD.academic_year_id
        AND status != 'paid';
        
        -- যদি স্ট্রাকচার inactive হয়ে যায়, তবে অ্যাসাইনমেন্টও নিষ্ক্রিয় করুন
        IF NEW.is_active = false THEN
            UPDATE public.fee_student_assignments
            SET is_active = false, effective_to = CURRENT_DATE, updated_at = NOW()
            WHERE fee_structure_id = OLD.id AND is_active = true;
        END IF;
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.cleanup_dues_on_structure_update() OWNER TO postgres;

--
-- Name: create_balance_sheet_account(character varying, character varying, numeric, character varying, character varying, character varying, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.create_balance_sheet_account(p_account_name character varying, p_account_category character varying, p_opening_balance numeric DEFAULT 0, p_account_number character varying DEFAULT NULL::character varying, p_bank_name character varying DEFAULT NULL::character varying, p_branch_name character varying DEFAULT NULL::character varying, p_notes text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
DECLARE
  v_new_id uuid;
  v_subtype varchar(20);
BEGIN
  -- ─── Validation ─────────────────────────────────────────────
  IF p_account_name IS NULL OR TRIM(p_account_name) = '' THEN
    RETURN jsonb_build_object(
      'success', false,
      'error', 'Account name is required'
    );
  END IF;

  IF p_account_category NOT IN (
    'asset', 'fixed_asset', 'current_asset',
    'liability', 'payable', 'loan',
    'equity', 'capital', 'drawing'
  ) THEN
    RETURN jsonb_build_object(
      'success', false,
      'error', 'Invalid account_category. Allowed: asset, fixed_asset, current_asset, liability, payable, loan, equity, capital, drawing'
    );
  END IF;

  -- ─── Duplicate check ────────────────────────────────────────
  IF EXISTS (
    SELECT 1 FROM public.financial_accounts
    WHERE LOWER(account_name) = LOWER(TRIM(p_account_name))
  ) THEN
    RETURN jsonb_build_object(
      'success', false,
      'error', 'Account already exists with this name'
    );
  END IF;

  -- ─── type constraint bypass: সবসময় 'cash' সেট করব ──────────
  -- আসল classification থাকবে account_category-তে
  v_subtype := 'cash';

  -- ─── Insert ─────────────────────────────────────────────────
  INSERT INTO public.financial_accounts (
    account_name,
    account_number,
    type,
    bank_name,
    branch_name,
    current_balance,
    is_active,
    account_category,
    is_balance_sheet,
    updated_at
  ) VALUES (
    TRIM(p_account_name),
    p_account_number,
    v_subtype,
    p_bank_name,
    p_branch_name,
    COALESCE(p_opening_balance, 0),
    true,
    p_account_category,
    true,
    NOW()
  )
  RETURNING id INTO v_new_id;

  RETURN jsonb_build_object(
    'success', true,
    'id', v_new_id,
    'account_name', p_account_name,
    'account_category', p_account_category,
    'opening_balance', p_opening_balance,
    'message', 'Balance Sheet account created successfully'
  );

EXCEPTION WHEN OTHERS THEN
  RETURN jsonb_build_object(
    'success', false,
    'error', SQLERRM
  );
END;
$$;


ALTER FUNCTION public.create_balance_sheet_account(p_account_name character varying, p_account_category character varying, p_opening_balance numeric, p_account_number character varying, p_bank_name character varying, p_branch_name character varying, p_notes text) OWNER TO postgres;

--
-- Name: FUNCTION create_balance_sheet_account(p_account_name character varying, p_account_category character varying, p_opening_balance numeric, p_account_number character varying, p_bank_name character varying, p_branch_name character varying, p_notes text); Type: COMMENT; Schema: public; Owner: postgres
--

COMMENT ON FUNCTION public.create_balance_sheet_account(p_account_name character varying, p_account_category character varying, p_opening_balance numeric, p_account_number character varying, p_bank_name character varying, p_branch_name character varying, p_notes text) IS 'Create a new Balance Sheet account (fixed_asset, liability, equity) without touching type constraint';


--
-- Name: create_inventory_issuance(text, uuid, text, jsonb, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.create_inventory_issuance(p_issued_to_type text, p_issued_to_id uuid, p_issued_to_name text, p_items jsonb, p_purpose text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_issuance_id UUID;
    v_issue_no TEXT;
    v_item JSONB;
    v_item_id UUID;
    v_quantity NUMERIC;
    v_affected INTEGER;
    v_current_stock NUMERIC;
    v_total_quantity NUMERIC := 0;
    v_unit TEXT;
    v_item_type TEXT;
    v_first_item_id UUID;
BEGIN
    -- Validate recipient type
    IF p_issued_to_type NOT IN ('staff', 'student') THEN
        RAISE EXCEPTION 'INVALID_RECIPIENT: Issued to type must be staff or student';
    END IF;

    -- Validate items
    IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
        RAISE EXCEPTION 'NO_ITEMS: At least one item is required';
    END IF;

    -- Get first item details
    v_first_item_id := (p_items->0->>'item_id')::UUID;
    
    -- Get item details
    SELECT item_type, unit INTO v_item_type, v_unit
    FROM public.inventory_items
    WHERE id = v_first_item_id;
    
    IF NOT FOUND THEN
        RAISE EXCEPTION 'INVALID_ITEM: Item not found';
    END IF;

    -- Validate stock for all items
    FOR v_item IN SELECT * FROM jsonb_array_elements(p_items)
    LOOP
        v_item_id := (v_item->>'item_id')::UUID;
        v_quantity := (v_item->>'quantity')::NUMERIC;

        IF v_quantity IS NULL OR v_quantity <= 0 THEN
            RAISE EXCEPTION 'INVALID_QUANTITY: Quantity must be positive for item %', v_item_id;
        END IF;

        SELECT current_stock INTO v_current_stock
        FROM public.inventory_items
        WHERE id = v_item_id AND is_active = true
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'INVALID_ITEM: Item not found or inactive';
        END IF;

        IF v_current_stock < v_quantity THEN
            RAISE EXCEPTION 'INSUFFICIENT_STOCK: Item has % available, but % requested', 
                v_current_stock, v_quantity;
        END IF;

        v_total_quantity := v_total_quantity + v_quantity;
    END LOOP;

    -- Generate issuance number
    v_issuance_id := gen_random_uuid();
    v_issue_no := 'ISS-' || to_char(CURRENT_DATE, 'YYYYMMDD') || '-' || 
                  LPAD(floor(random() * 9999)::TEXT, 4, '0');

    -- Insert issuance header
    INSERT INTO public.inventory_issuances (
        id,
        issue_no,
        issuance_no,
        item_id,
        item_type,
        issued_to_type,
        issued_to_id,
        issued_to_name,
        quantity,
        unit,
        issuance_date,
        purpose,
        status,
        created_at
    ) VALUES (
        v_issuance_id,
        v_issue_no,
        v_issue_no,
        v_first_item_id,
        v_item_type,
        p_issued_to_type,
        p_issued_to_id,
        p_issued_to_name,
        v_total_quantity,
        v_unit,
        CURRENT_DATE,
        p_purpose,
        'issued',
        NOW()
    );

    -- Insert issuance items and update stock
    FOR v_item IN SELECT * FROM jsonb_array_elements(p_items)
    LOOP
        v_item_id := (v_item->>'item_id')::UUID;
        v_quantity := (v_item->>'quantity')::NUMERIC;

        -- Insert issuance item
        INSERT INTO public.inventory_issuance_items (
            issuance_id,
            item_id,
            quantity,
            created_at
        ) VALUES (
            v_issuance_id,
            v_item_id,
            v_quantity,
            NOW()
        );

        -- Update stock
        UPDATE public.inventory_items
        SET current_stock = current_stock - v_quantity
        WHERE id = v_item_id AND current_stock >= v_quantity;

        GET DIAGNOSTICS v_affected = ROW_COUNT;
        IF v_affected = 0 THEN
            RAISE EXCEPTION 'INSUFFICIENT_STOCK: Item has insufficient stock';
        END IF;
    END LOOP;

    -- Return success response
    RETURN jsonb_build_object(
        'success', true,
        'issuance_id', v_issuance_id::TEXT,
        'issue_no', v_issue_no,
        'message', 'Issuance created successfully'
    );

EXCEPTION
    WHEN OTHERS THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', SQLERRM,
            'message', 'Failed to create issuance'
        );
END;
$$;


ALTER FUNCTION public.create_inventory_issuance(p_issued_to_type text, p_issued_to_id uuid, p_issued_to_name text, p_items jsonb, p_purpose text) OWNER TO postgres;

--
-- Name: create_inventory_purchase(uuid, date, text, jsonb, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.create_inventory_purchase(p_supplier_id uuid, p_purchase_date date, p_narration text, p_items jsonb, p_status text DEFAULT 'received'::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
  v_purchase_id UUID;
  v_total_amount NUMERIC(12,2) := 0;
  v_item JSONB;
  v_item_id UUID;
  v_quantity NUMERIC;
  v_unit_price NUMERIC;
  v_total_price NUMERIC;
BEGIN
  -- Validate supplier
  IF p_supplier_id IS NULL THEN
    RAISE EXCEPTION 'INVALID_SUPPLIER: Supplier ID is required';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.inventory_suppliers
    WHERE id = p_supplier_id
  ) THEN
    RAISE EXCEPTION 'INVALID_SUPPLIER: Supplier not found';
  END IF;

  -- Validate items
  IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'NO_ITEMS: At least one item is required';
  END IF;

  -- Generate purchase ID
  v_purchase_id := gen_random_uuid();

  -- Validate items and calculate total
  FOR v_item IN
    SELECT value
    FROM jsonb_array_elements(p_items)
  LOOP

    v_item_id := (v_item->>'item_id')::UUID;
    v_quantity := (v_item->>'quantity')::NUMERIC;
    v_unit_price := (v_item->>'purchase_price')::NUMERIC;

    IF NOT EXISTS (
      SELECT 1
      FROM public.inventory_items
      WHERE id = v_item_id
        AND is_active = true
    ) THEN
      RAISE EXCEPTION 'INVALID_ITEM: Item not found or inactive';
    END IF;

    IF v_quantity IS NULL OR v_quantity <= 0 THEN
      RAISE EXCEPTION
        'INVALID_QUANTITY: Quantity must be positive for item %',
        v_item_id;
    END IF;

    IF v_unit_price IS NULL OR v_unit_price < 0 THEN
      RAISE EXCEPTION
        'INVALID_PRICE: Purchase price cannot be negative for item %',
        v_item_id;
    END IF;

    v_total_price := v_quantity * v_unit_price;
    v_total_amount := v_total_amount + v_total_price;

  END LOOP;

  -- Insert purchase header
  INSERT INTO public.inventory_purchases (
    id,
    purchase_no,
    supplier_id,
    purchase_date,
    narration,
    total_amount,
    status,
    created_at
  )
  VALUES (
    v_purchase_id,
    'PUR-' ||
      to_char(p_purchase_date, 'YYYYMMDD') ||
      '-' ||
      floor(random() * 1000)::TEXT,
    p_supplier_id,
    p_purchase_date,
    p_narration,
    v_total_amount,
    p_status,
    NOW()
  );

  -- Insert purchase items + increase stock
  FOR v_item IN
    SELECT value
    FROM jsonb_array_elements(p_items)
  LOOP

    v_item_id := (v_item->>'item_id')::UUID;
    v_quantity := (v_item->>'quantity')::NUMERIC;
    v_unit_price := (v_item->>'purchase_price')::NUMERIC;
    v_total_price := v_quantity * v_unit_price;

    -- IMPORTANT:
    -- Database column is unit_price, not purchase_price
    INSERT INTO public.inventory_purchase_items (
      purchase_id,
      item_id,
      quantity,
      unit_price,
      total_price,
      created_at
    )
    VALUES (
      v_purchase_id,
      v_item_id,
      v_quantity,
      v_unit_price,
      v_total_price,
      NOW()
    );

    -- Increase stock
    UPDATE public.inventory_items
    SET current_stock = current_stock + v_quantity
    WHERE id = v_item_id;

  END LOOP;

  -- Update supplier due
  UPDATE public.inventory_suppliers
  SET current_due = current_due + v_total_amount
  WHERE id = p_supplier_id;

  RETURN jsonb_build_object(
    'success', true,
    'purchase_id', v_purchase_id::TEXT,
    'total_amount', v_total_amount
  );

EXCEPTION
  WHEN OTHERS THEN
    RAISE EXCEPTION '%', SQLERRM;
END;
$$;


ALTER FUNCTION public.create_inventory_purchase(p_supplier_id uuid, p_purchase_date date, p_narration text, p_items jsonb, p_status text) OWNER TO postgres;

--
-- Name: create_inventory_sale(uuid, date, text, jsonb, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.create_inventory_sale(p_student_id uuid, p_sale_date date, p_narration text, p_items jsonb, p_status text DEFAULT 'completed'::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
  v_sale_id UUID;
  v_total_amount NUMERIC(12,2) := 0;

  v_item JSONB;
  v_item_id UUID;
  v_quantity NUMERIC;
  v_unit_price NUMERIC;
  v_total_price NUMERIC;

  v_affected INTEGER;
  v_current_stock NUMERIC;
BEGIN

  -- ==========================================================
  -- Validate student
  -- ==========================================================

  IF p_student_id IS NULL THEN
    RAISE EXCEPTION
      'INVALID_STUDENT: Student ID is required';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.students
    WHERE id = p_student_id
      AND status = 'active'
  ) THEN
    RAISE EXCEPTION
      'INVALID_STUDENT: Student not found or not active';
  END IF;

  -- ==========================================================
  -- Validate items
  -- ==========================================================

  IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION
      'NO_ITEMS: At least one item is required';
  END IF;

  v_sale_id := gen_random_uuid();

  -- ==========================================================
  -- Calculate total + validate stock
  -- ==========================================================

  FOR v_item IN
    SELECT value
    FROM jsonb_array_elements(p_items)
  LOOP

    v_item_id := (v_item->>'item_id')::UUID;
    v_quantity := (v_item->>'quantity')::NUMERIC;
    v_unit_price := (v_item->>'selling_price')::NUMERIC;

    IF v_quantity IS NULL OR v_quantity <= 0 THEN
      RAISE EXCEPTION
        'INVALID_QUANTITY: Quantity must be positive for item %',
        v_item_id;
    END IF;

    IF v_unit_price IS NULL OR v_unit_price < 0 THEN
      RAISE EXCEPTION
        'INVALID_PRICE: Selling price cannot be negative for item %',
        v_item_id;
    END IF;

    IF NOT EXISTS (
      SELECT 1
      FROM public.inventory_items
      WHERE id = v_item_id
        AND item_type = 'saleable'
        AND is_active = true
    ) THEN
      RAISE EXCEPTION
        'INVALID_ITEM: Item not found, not saleable, or inactive';
    END IF;

    SELECT current_stock
    INTO v_current_stock
    FROM public.inventory_items
    WHERE id = v_item_id
    FOR UPDATE;

    IF v_current_stock < v_quantity THEN
      RAISE EXCEPTION
        'INSUFFICIENT_STOCK: Item % has % available, but % requested',
        v_item_id,
        v_current_stock,
        v_quantity;
    END IF;

    v_total_price := v_quantity * v_unit_price;
    v_total_amount := v_total_amount + v_total_price;

  END LOOP;

  -- ==========================================================
  -- Insert sale header
  -- ==========================================================

  INSERT INTO public.inventory_sales (
    id,
    invoice_no,
    sale_no,
    student_id,
    sale_date,
    subtotal,
    discount,
    net_amount,
    paid_amount,
    due_amount,
    status,
    narration,
    created_at
  )
  VALUES (
    v_sale_id,

    'INV-' ||
      to_char(p_sale_date, 'YYYYMMDD') ||
      '-' ||
      floor(random() * 1000)::TEXT,

    'SAL-' ||
      to_char(p_sale_date, 'YYYYMMDD') ||
      '-' ||
      floor(random() * 1000)::TEXT,

    p_student_id,
    p_sale_date,
    v_total_amount,
    0,
    v_total_amount,
    0,
    0,
    p_status,
    p_narration,
    NOW()
  );

  -- ==========================================================
  -- Insert sale items + atomic stock deduction
  -- ==========================================================

  FOR v_item IN
    SELECT value
    FROM jsonb_array_elements(p_items)
  LOOP

    v_item_id := (v_item->>'item_id')::UUID;
    v_quantity := (v_item->>'quantity')::NUMERIC;
    v_unit_price := (v_item->>'selling_price')::NUMERIC;

    v_total_price := v_quantity * v_unit_price;

    INSERT INTO public.inventory_sale_items (
      sale_id,
      item_id,
      quantity,
      unit_price,
      total_price,
      created_at
    )
    VALUES (
      v_sale_id,
      v_item_id,
      v_quantity,
      v_unit_price,
      v_total_price,
      NOW()
    );

    UPDATE public.inventory_items
    SET current_stock = current_stock - v_quantity
    WHERE id = v_item_id
      AND current_stock >= v_quantity;

    GET DIAGNOSTICS v_affected = ROW_COUNT;

    IF v_affected = 0 THEN
      RAISE EXCEPTION
        'INSUFFICIENT_STOCK: Item % has insufficient stock',
        v_item_id;
    END IF;

  END LOOP;

  RETURN jsonb_build_object(
    'success', true,
    'sale_id', v_sale_id::TEXT,
    'net_amount', v_total_amount
  );

EXCEPTION
  WHEN OTHERS THEN
    RAISE EXCEPTION '%', SQLERRM;
END;
$$;


ALTER FUNCTION public.create_inventory_sale(p_student_id uuid, p_sale_date date, p_narration text, p_items jsonb, p_status text) OWNER TO postgres;

--
-- Name: create_leave_balance_on_staff_create(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.create_leave_balance_on_staff_create() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    INSERT INTO public.leave_balances (staff_id, category_name, total_days, used_days, remaining_days)
    SELECT NEW.id, name, days_per_year, 0, days_per_year
    FROM public.leave_categories;
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.create_leave_balance_on_staff_create() OWNER TO postgres;

--
-- Name: delete_sale_and_restore_stock(uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.delete_sale_and_restore_stock(p_sale_id uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
  v_sale_items RECORD;
  v_total_restored INTEGER := 0;
BEGIN
  FOR v_sale_items IN 
    SELECT item_id, quantity 
    FROM public.inventory_sale_items 
    WHERE sale_id = p_sale_id
  LOOP
    UPDATE public.inventory_items
    SET current_stock = current_stock + v_sale_items.quantity
    WHERE id = v_sale_items.item_id;
    
    v_total_restored := v_total_restored + 1;
  END LOOP;
  
  DELETE FROM public.inventory_sale_items WHERE sale_id = p_sale_id;
  DELETE FROM public.inventory_sales WHERE id = p_sale_id;
  
  RETURN jsonb_build_object(
    'success', true,
    'message', 'Sale deleted and stock restored',
    'items_restored', v_total_restored
  );
  
EXCEPTION WHEN OTHERS THEN
  RETURN jsonb_build_object('success', false, 'error', SQLERRM);
END;
$$;


ALTER FUNCTION public.delete_sale_and_restore_stock(p_sale_id uuid) OWNER TO postgres;

--
-- Name: dev_backfill_salary_balances(integer, integer); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.dev_backfill_salary_balances(p_year integer, p_up_to_month integer DEFAULT 12) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
  v_month int;
  v_month_str text;
  v_r record;
  v_calc record;
  v_created int := 0;
  v_skipped int := 0;
BEGIN
  FOR v_month IN 1..p_up_to_month LOOP
    v_month_str := CASE v_month
      WHEN 1 THEN 'January'   WHEN 2 THEN 'February'
      WHEN 3 THEN 'March'     WHEN 4 THEN 'April'
      WHEN 5 THEN 'May'       WHEN 6 THEN 'June'
      WHEN 7 THEN 'July'      WHEN 8 THEN 'August'
      WHEN 9 THEN 'September' WHEN 10 THEN 'October'
      WHEN 11 THEN 'November' WHEN 12 THEN 'December'
    END;

    FOR v_r IN
      SELECT id FROM public.staff
      WHERE status IN ('active', 'on_leave')
        AND salary_category_id IS NOT NULL
    LOOP
      -- Skip if exists
      IF EXISTS (
        SELECT 1 FROM public.salary_balances
        WHERE staff_id = v_r.id 
          AND month = v_month_str 
          AND year = p_year
      ) THEN
        v_skipped := v_skipped + 1;
        CONTINUE;
      END IF;

      -- Calculate
      SELECT * INTO v_calc
      FROM public.calculate_staff_salary(v_r.id, v_month, p_year);

      IF v_calc.is_blocked THEN
        v_skipped := v_skipped + 1;
        CONTINUE;
      END IF;

      INSERT INTO public.salary_balances (
        staff_id, month, year, expected_salary,
        paid_amount, due_amount, balance, status, due_date
      ) VALUES (
        v_r.id, v_month_str, p_year, v_calc.net_salary,
        0, v_calc.net_salary, v_calc.net_salary, 'pending',
        (make_date(p_year, v_month, 1) + INTERVAL '1 month')::date
      );

      v_created := v_created + 1;
    END LOOP;
  END LOOP;

  RETURN jsonb_build_object(
    'year', p_year,
    'up_to_month', p_up_to_month,
    'created', v_created,
    'skipped', v_skipped
  );
END;
$$;


ALTER FUNCTION public.dev_backfill_salary_balances(p_year integer, p_up_to_month integer) OWNER TO postgres;

--
-- Name: dev_generate_oct_2026(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.dev_generate_oct_2026() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
  v_r record;
  v_calc record;
  v_prev_advance numeric := 0;
  v_net numeric;
  v_created int := 0;
BEGIN
  FOR v_r IN
    SELECT id, name FROM staff 
    WHERE status IN ('active', 'on_leave') 
      AND salary_category_id IS NOT NULL
  LOOP
    IF EXISTS (
      SELECT 1 FROM salary_balances 
      WHERE staff_id = v_r.id AND month = 'October' AND year = 2026
    ) THEN
      CONTINUE;
    END IF;

    SELECT * INTO v_calc FROM calculate_staff_salary(v_r.id, 10, 2026);
    
    IF v_calc.is_blocked THEN CONTINUE; END IF;

    -- Check for advance from Sep
    SELECT COALESCE(SUM(paid_amount - expected_salary), 0)
    INTO v_prev_advance
    FROM salary_balances
    WHERE staff_id = v_r.id
      AND paid_amount > expected_salary
      AND year = 2026
      AND CASE month
        WHEN 'January' THEN 1 WHEN 'February' THEN 2
        WHEN 'March' THEN 3 WHEN 'April' THEN 4
        WHEN 'May' THEN 5 WHEN 'June' THEN 6
        WHEN 'July' THEN 7 WHEN 'August' THEN 8
        WHEN 'September' THEN 9
        ELSE 0
      END < 10;

    v_net := GREATEST(0, v_calc.net_salary - v_prev_advance);

    INSERT INTO salary_balances (
      staff_id, month, year, expected_salary, paid_amount,
      due_amount, balance, status, due_date
    ) VALUES (
      v_r.id, 'October', 2026, v_net, 0, v_net, v_net,
      'pending', '2026-11-01'
    );
    v_created := v_created + 1;
  END LOOP;

  RETURN jsonb_build_object('created', v_created);
END;
$$;


ALTER FUNCTION public.dev_generate_oct_2026() OWNER TO postgres;

--
-- Name: dev_reset_salary_test_data(integer); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.dev_reset_salary_test_data(p_from_year integer DEFAULT 2026) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
  v_payments_deleted int := 0;
  v_balances_deleted int := 0;
  v_finance_deleted int := 0;
BEGIN
  -- ✅ Use source_type/source_id (existing columns)
  DELETE FROM public.finance_transactions 
  WHERE source_type = 'salary_payment'
    AND date >= make_date(p_from_year, 1, 1);
  GET DIAGNOSTICS v_finance_deleted = ROW_COUNT;
  
  -- Delete salary payments (trigger auto-handles finance cleanup + balance reset)
  DELETE FROM public.salary_payments 
  WHERE year >= p_from_year;
  GET DIAGNOSTICS v_payments_deleted = ROW_COUNT;
  
  -- Delete salary balances (they'll regenerate on next auto-gen)
  DELETE FROM public.salary_balances 
  WHERE year >= p_from_year;
  GET DIAGNOSTICS v_balances_deleted = ROW_COUNT;
  
  RETURN jsonb_build_object(
    'success', true,
    'from_year', p_from_year,
    'finance_deleted', v_finance_deleted,
    'payments_deleted', v_payments_deleted,
    'balances_deleted', v_balances_deleted
  );
END;
$$;


ALTER FUNCTION public.dev_reset_salary_test_data(p_from_year integer) OWNER TO postgres;

--
-- Name: edit_inventory_purchase(uuid, uuid, text, text, text, jsonb); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.edit_inventory_purchase(p_purchase_id uuid, p_supplier_id uuid, p_purchase_date text, p_narration text, p_status text, p_items jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_total_amount NUMERIC(12,2) := 0;
    v_item JSONB;
    v_item_id UUID;
    v_quantity NUMERIC;
    v_unit_price NUMERIC;
    v_total_price NUMERIC;
    v_purchase_date DATE;
BEGIN
    -- Convert text to date
    v_purchase_date := p_purchase_date::DATE;
    
    -- Validate supplier
    IF NOT EXISTS (SELECT 1 FROM public.inventory_suppliers WHERE id = p_supplier_id) THEN
        RETURN jsonb_build_object('success', false, 'error', 'Supplier not found');
    END IF;
    
    -- Validate items
    IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
        RETURN jsonb_build_object('success', false, 'error', 'No items provided');
    END IF;
    
    -- Delete existing purchase items
    DELETE FROM public.inventory_purchase_items WHERE purchase_id = p_purchase_id;
    
    -- Process items
    FOR v_item IN SELECT * FROM jsonb_array_elements(p_items)
    LOOP
        v_item_id := (v_item->>'item_id')::UUID;
        v_quantity := (v_item->>'quantity')::NUMERIC;
        v_unit_price := (v_item->>'unit_price')::NUMERIC;
        
        IF v_unit_price IS NULL THEN
            v_unit_price := (v_item->>'purchase_price')::NUMERIC;
        END IF;
        
        IF v_quantity <= 0 THEN
            RETURN jsonb_build_object('success', false, 'error', 'Invalid quantity');
        END IF;
        
        v_total_price := v_quantity * v_unit_price;
        v_total_amount := v_total_amount + v_total_price;
        
        INSERT INTO public.inventory_purchase_items (
            purchase_id, item_id, quantity, unit_price, total_price, created_at
        ) VALUES (
            p_purchase_id, v_item_id, v_quantity, v_unit_price, v_total_price, NOW()
        );
    END LOOP;
    
    -- Update purchase header
    UPDATE public.inventory_purchases
    SET 
        supplier_id = p_supplier_id,
        purchase_date = v_purchase_date,
        narration = p_narration,
        status = p_status,
        total_amount = v_total_amount,
        updated_at = NOW()
    WHERE id = p_purchase_id;
    
    RETURN jsonb_build_object(
        'success', true,
        'purchase_id', p_purchase_id::TEXT,
        'total_amount', v_total_amount
    );
    
EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('success', false, 'error', SQLERRM);
END;
$$;


ALTER FUNCTION public.edit_inventory_purchase(p_purchase_id uuid, p_supplier_id uuid, p_purchase_date text, p_narration text, p_status text, p_items jsonb) OWNER TO postgres;

--
-- Name: execute_carry_forward(uuid, uuid, uuid[]); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.execute_carry_forward(p_source_year_id uuid, p_target_year_id uuid, p_student_ids uuid[] DEFAULT NULL::uuid[]) RETURNS jsonb
    LANGUAGE plpgsql
    AS $$
DECLARE
  v_result jsonb := '[]'::jsonb;
  v_invoice RECORD;
  v_created_count int := 0;
  v_skipped_count int := 0;
  v_log_id uuid;
  v_target_start_date date;
  v_student_filter text;
BEGIN
  -- Target year-এর start_date
  SELECT start_date INTO v_target_start_date
  FROM public.academic_years
  WHERE id = p_target_year_id;
  
  IF v_target_start_date IS NULL THEN
    RAISE EXCEPTION 'Target academic year not found: %', p_target_year_id;
  END IF;
  
  -- Log শুরু
  INSERT INTO public.year_rollover_log
    (source_year_id, target_year_id, step, status, detail)
  VALUES
    (p_source_year_id, p_target_year_id, 'carry_forward', 'running',
     jsonb_build_object('started_at', now()))
  RETURNING id INTO v_log_id;
  
  -- Student filter তৈরি
  IF p_student_ids IS NOT NULL AND array_length(p_student_ids, 1) > 0 THEN
    v_student_filter := 'AND fi.student_id = ANY(' || quote_literal(p_student_ids) || '::uuid[])';
  ELSE
    v_student_filter := '';
  END IF;
  
  -- প্রতিটি due invoice-এর জন্য carry-forward তৈরি
  FOR v_invoice IN
    EXECUTE format('
      SELECT 
        fi.id,
        fi.student_id,
        fi.academic_year_id,
        fi.due_amount,
        fi.month
      FROM public.fee_invoices fi
      WHERE fi.academic_year_id = %L
        AND fi.due_amount > 0
        AND fi.status != ''paid''
        AND fi.is_carry_forward = false
        %s
        AND fi.student_id IN (
          SELECT id FROM public.students 
          WHERE academic_year_id = %L
          AND status = ''active''
        )
    ', p_source_year_id, v_student_filter, p_source_year_id)
  LOOP
    BEGIN
      INSERT INTO public.fee_invoices
        (student_id, academic_year_id, month, amount, total, due_amount, status,
         due_date, is_carry_forward, source_invoice_id)
      VALUES (
        v_invoice.student_id,
        p_target_year_id,
        0,  -- carry-forward মাস
        v_invoice.due_amount,
        v_invoice.due_amount,
        v_invoice.due_amount,
        'pending',
        v_target_start_date + INTERVAL '15 days',
        true,
        v_invoice.id
      )
      ON CONFLICT (source_invoice_id) DO NOTHING;
      
      v_created_count := v_created_count + 1;
      
      v_result := v_result || jsonb_build_object(
        'student_id', v_invoice.student_id,
        'source_invoice_id', v_invoice.id,
        'amount', v_invoice.due_amount,
        'status', 'created'
      );
      
    EXCEPTION WHEN OTHERS THEN
      v_skipped_count := v_skipped_count + 1;
      v_result := v_result || jsonb_build_object(
        'student_id', v_invoice.student_id,
        'source_invoice_id', v_invoice.id,
        'error', SQLERRM,
        'status', 'skipped'
      );
    END;
  END LOOP;
  
  -- Log আপডেট
  UPDATE public.year_rollover_log
  SET status = 'completed',
      detail = jsonb_build_object(
        'created_count', v_created_count,
        'skipped_count', v_skipped_count,
        'completed_at', now(),
        'results', v_result
      )
  WHERE id = v_log_id;
  
  RETURN jsonb_build_object(
    'success', true,
    'log_id', v_log_id,
    'created_count', v_created_count,
    'skipped_count', v_skipped_count,
    'details', v_result
  );
END;
$$;


ALTER FUNCTION public.execute_carry_forward(p_source_year_id uuid, p_target_year_id uuid, p_student_ids uuid[]) OWNER TO postgres;

--
-- Name: execute_finance_rollover(uuid, uuid, uuid[]); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.execute_finance_rollover(p_source_year_id uuid, p_target_year_id uuid, p_account_ids uuid[] DEFAULT NULL::uuid[]) RETURNS jsonb
    LANGUAGE plpgsql
    AS $$
DECLARE
  v_result jsonb := '[]'::jsonb;
  v_account RECORD;
  v_target_start date;
  v_source_name text;
  v_target_name text;
  v_voucher_no text;
  v_created int := 0;
  v_skipped int := 0;
  v_log_id uuid;
BEGIN
  SELECT start_date INTO v_target_start
  FROM public.financial_years WHERE id = p_target_year_id;
  
  SELECT year_name INTO v_source_name FROM public.financial_years WHERE id = p_source_year_id;
  SELECT year_name INTO v_target_name FROM public.financial_years WHERE id = p_target_year_id;
  
  IF v_target_start IS NULL THEN
    RAISE EXCEPTION 'Target financial year not found';
  END IF;
  
  -- Log শুরু
  INSERT INTO public.year_rollover_log
    (source_year_id, target_year_id, step, status, detail)
  VALUES
    (p_source_year_id, p_target_year_id, 'finance_rollover', 'running',
     jsonb_build_object('started_at', now()))
  RETURNING id INTO v_log_id;
  
  -- প্রতিটি অ্যাকাউন্টের জন্য opening voucher তৈরি
  FOR v_account IN
    SELECT id, account_name, current_balance, account_category
    FROM public.financial_accounts
    WHERE is_active = true
      AND (p_account_ids IS NULL OR id = ANY(p_account_ids))
  LOOP
    BEGIN
      -- শুধু balance sheet accounts এর জন্য opening voucher
      IF v_account.current_balance IS NOT NULL AND v_account.current_balance != 0 THEN
        -- চেক করুন এই বছরে already opening voucher আছে কি না
        IF NOT EXISTS (
          SELECT 1 FROM public.vouchers
          WHERE financial_account_id = v_account.id
            AND voucher_date = v_target_start
            AND narration LIKE 'Opening Balance%'
        ) THEN
          -- নতুন voucher number তৈরি
          v_voucher_no := 'OB-' || EXTRACT(YEAR FROM v_target_start)::text || '-' || 
                          LPAD((SELECT COUNT(*) + 1 FROM public.vouchers WHERE voucher_date = v_target_start)::text, 4, '0');
          
          INSERT INTO public.vouchers
            (voucher_no, voucher_type, voucher_date, financial_account_id, 
             total_amount, paid_to_received_from, reference_no, narration)
          VALUES (
            v_voucher_no,
            CASE WHEN v_account.current_balance > 0 THEN 'receipt' ELSE 'payment' END,
            v_target_start,
            v_account.id,
            ABS(v_account.current_balance),
            'Opening Balance — ' || v_source_name,
            'OPENING-' || v_target_name,
            'Opening Balance for ' || v_target_name || ' (from ' || v_source_name || ')'
          );
          
          v_created := v_created + 1;
          v_result := v_result || jsonb_build_object(
            'account_id', v_account.id,
            'account_name', v_account.account_name,
            'balance', v_account.current_balance,
            'voucher_no', v_voucher_no,
            'status', 'created'
          );
        ELSE
          v_skipped := v_skipped + 1;
          v_result := v_result || jsonb_build_object(
            'account_id', v_account.id,
            'account_name', v_account.account_name,
            'status', 'already_exists'
          );
        END IF;
      END IF;
    EXCEPTION WHEN OTHERS THEN
      v_skipped := v_skipped + 1;
      v_result := v_result || jsonb_build_object(
        'account_id', v_account.id,
        'account_name', v_account.account_name,
        'error', SQLERRM,
        'status', 'failed'
      );
    END;
  END LOOP;
  
  -- Log আপডেট
  UPDATE public.year_rollover_log
  SET status = 'completed',
      detail = jsonb_build_object(
        'created', v_created,
        'skipped', v_skipped,
        'completed_at', now(),
        'results', v_result
      )
  WHERE id = v_log_id;
  
  -- Source year ক্লোজড চিহ্নিত করুন
  UPDATE public.financial_years
  SET is_closed = true, closed_at = now()
  WHERE id = p_source_year_id;
  
  RETURN jsonb_build_object(
    'success', true,
    'log_id', v_log_id,
    'created', v_created,
    'skipped', v_skipped,
    'details', v_result
  );
END;
$$;


ALTER FUNCTION public.execute_finance_rollover(p_source_year_id uuid, p_target_year_id uuid, p_account_ids uuid[]) OWNER TO postgres;

--
-- Name: execute_inventory_rollover(uuid, uuid, uuid[]); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.execute_inventory_rollover(p_source_year_id uuid, p_target_year_id uuid, p_item_ids uuid[] DEFAULT NULL::uuid[]) RETURNS jsonb
    LANGUAGE plpgsql
    AS $$
DECLARE
  v_result jsonb := '[]'::jsonb;
  v_item RECORD;
  v_created int := 0;
  v_skipped int := 0;
  v_target_start_date date;
  v_log_id uuid;
BEGIN
  SELECT start_date INTO v_target_start_date
  FROM public.academic_years WHERE id = p_target_year_id;
  
  IF v_target_start_date IS NULL THEN
    RAISE EXCEPTION 'Target academic year not found';
  END IF;
  
  -- Log শুরু
  INSERT INTO public.year_rollover_log
    (source_year_id, target_year_id, step, status, detail)
  VALUES
    (p_source_year_id, p_target_year_id, 'inventory_rollover', 'running',
     jsonb_build_object('started_at', now()))
  RETURNING id INTO v_log_id;
  
  -- প্রতিটি আইটেমের জন্য opening movement তৈরি
  FOR v_item IN
    SELECT id, name, current_stock, purchase_price
    FROM public.inventory_items
    WHERE is_active = true
      AND current_stock > 0
      AND (p_item_ids IS NULL OR id = ANY(p_item_ids))
  LOOP
    BEGIN
      -- চেক করুন এই আইটেমের জন্য এই বছরে opening movement আছে কি না
      IF NOT EXISTS (
        SELECT 1 FROM public.inventory_stock_movements
        WHERE item_id = v_item.id
          AND academic_year_id = p_target_year_id
          AND movement_type = 'opening'
      ) THEN
        INSERT INTO public.inventory_stock_movements
          (item_id, academic_year_id, movement_type, quantity, unit_cost, 
           movement_date, notes)
        VALUES (
          v_item.id,
          p_target_year_id,
          'opening',
          v_item.current_stock,
          v_item.purchase_price,
          v_target_start_date,
          'Opening stock for academic year ' || (SELECT year_name FROM public.academic_years WHERE id = p_target_year_id)
        );
        
        v_created := v_created + 1;
        v_result := v_result || jsonb_build_object(
          'item_id', v_item.id,
          'item_name', v_item.name,
          'stock', v_item.current_stock,
          'status', 'created'
        );
      ELSE
        v_skipped := v_skipped + 1;
        v_result := v_result || jsonb_build_object(
          'item_id', v_item.id,
          'item_name', v_item.name,
          'status', 'already_exists'
        );
      END IF;
    EXCEPTION WHEN OTHERS THEN
      v_skipped := v_skipped + 1;
      v_result := v_result || jsonb_build_object(
        'item_id', v_item.id,
        'item_name', v_item.name,
        'error', SQLERRM,
        'status', 'failed'
      );
    END;
  END LOOP;
  
  -- Log আপডেট
  UPDATE public.year_rollover_log
  SET status = 'completed',
      detail = jsonb_build_object(
        'created', v_created,
        'skipped', v_skipped,
        'completed_at', now(),
        'results', v_result
      )
  WHERE id = v_log_id;
  
  RETURN jsonb_build_object(
    'success', true,
    'log_id', v_log_id,
    'created', v_created,
    'skipped', v_skipped,
    'details', v_result
  );
END;
$$;


ALTER FUNCTION public.execute_inventory_rollover(p_source_year_id uuid, p_target_year_id uuid, p_item_ids uuid[]) OWNER TO postgres;

--
-- Name: execute_promotion_and_rollover(uuid, uuid, uuid[], jsonb); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.execute_promotion_and_rollover(p_source_year_id uuid, p_target_year_id uuid, p_student_ids uuid[], p_promoted_class_ids jsonb DEFAULT '{}'::jsonb) RETURNS jsonb
    LANGUAGE plpgsql
    AS $$
DECLARE
  v_result jsonb := '[]'::jsonb;
  v_student RECORD;
  v_new_class_id uuid;
  v_due_amount numeric;
  v_enrollment_id uuid;
  v_invoice_created boolean;
  v_created_enrollments int := 0;
  v_created_invoices int := 0;
  v_skipped int := 0;
  v_log_id uuid;
  v_target_start_date date;
BEGIN
  SELECT start_date INTO v_target_start_date
  FROM public.academic_years WHERE id = p_target_year_id;
  
  -- Log শুরু
  INSERT INTO public.year_rollover_log
    (source_year_id, target_year_id, step, status, detail)
  VALUES
    (p_source_year_id, p_target_year_id, 'promotion_and_fees', 'running',
     jsonb_build_object('started_at', now(), 'student_count', array_length(p_student_ids, 1)))
  RETURNING id INTO v_log_id;
  
  -- প্রতিটি ছাত্রের জন্য
  FOR v_student IN
    SELECT s.id, s.name, s.class_id, s.section_id, s.class_roll
    FROM public.students s
    WHERE s.id = ANY(p_student_ids)
  LOOP
    BEGIN
      -- নতুন ক্লাস নির্ধারণ: p_promoted_class_ids-এ থাকলে সেটি, নাহলে পুরোনো ক্লাস
      v_new_class_id := COALESCE(
        (p_promoted_class_ids->>v_student.id::text)::uuid,
        v_student.class_id
      );
      
      -- ১. Enrollment তৈরি (২০২৭ এর জন্য)
      INSERT INTO public.student_enrollments
        (student_id, academic_year_id, class_id, section_id, roll_no, enrollment_status, enrolled_on)
      VALUES (
        v_student.id,
        p_target_year_id,
        v_new_class_id,
        v_student.section_id,
        v_student.class_roll,
        'active',
        v_target_start_date
      )
      ON CONFLICT (student_id, academic_year_id) DO NOTHING
      RETURNING id INTO v_enrollment_id;
      
      IF v_enrollment_id IS NOT NULL THEN
        v_created_enrollments := v_created_enrollments + 1;
      END IF;
      
      -- ২. মোট বকেয়া বের করুন
      SELECT COALESCE(SUM(due_amount), 0) INTO v_due_amount
      FROM public.student_fee_dues
      WHERE student_id = v_student.id
        AND academic_year_id = p_source_year_id
        AND due_amount > 0;
      
      -- ৩. বকেয়া > ০ হলে carry-forward invoice তৈরি
      IF v_due_amount > 0 THEN
        -- চেক করুন এই ছাত্রের জন্য এই source_year_id থেকে carry-forward invoice আছে কি না
        IF NOT EXISTS (
          SELECT 1 FROM public.fee_invoices
          WHERE student_id = v_student.id
            AND academic_year_id = p_target_year_id
            AND is_carry_forward = true
        ) THEN
          INSERT INTO public.fee_invoices
            (student_id, academic_year_id, month, amount, total, due_amount, status,
             due_date, is_carry_forward, source_invoice_id)
          VALUES (
            v_student.id,
            p_target_year_id,
            0,
            v_due_amount,
            v_due_amount,
            v_due_amount,
            'pending',
            v_target_start_date + INTERVAL '15 days',
            true,
            NULL  -- source_invoice_id (যদি একাধিক due invoice থাকে তবে NULL)
          );
          v_created_invoices := v_created_invoices + 1;
        END IF;
      END IF;
      
      v_result := v_result || jsonb_build_object(
        'student_id', v_student.id,
        'student_name', v_student.name,
        'enrollment_created', v_enrollment_id IS NOT NULL,
        'due_amount', v_due_amount,
        'invoice_created', v_due_amount > 0,
        'new_class_id', v_new_class_id
      );
      
    EXCEPTION WHEN OTHERS THEN
      v_skipped := v_skipped + 1;
      v_result := v_result || jsonb_build_object(
        'student_id', v_student.id,
        'student_name', v_student.name,
        'error', SQLERRM
      );
    END;
  END LOOP;
  
  -- Log আপডেট
  UPDATE public.year_rollover_log
  SET status = 'completed',
      detail = jsonb_build_object(
        'created_enrollments', v_created_enrollments,
        'created_invoices', v_created_invoices,
        'skipped', v_skipped,
        'completed_at', now(),
        'results', v_result
      )
  WHERE id = v_log_id;
  
  RETURN jsonb_build_object(
    'success', true,
    'log_id', v_log_id,
    'created_enrollments', v_created_enrollments,
    'created_invoices', v_created_invoices,
    'skipped', v_skipped,
    'details', v_result
  );
END;
$$;


ALTER FUNCTION public.execute_promotion_and_rollover(p_source_year_id uuid, p_target_year_id uuid, p_student_ids uuid[], p_promoted_class_ids jsonb) OWNER TO postgres;

--
-- Name: fee_structure_version_trigger(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.fee_structure_version_trigger() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
  INSERT INTO fee_structure_versions (structure_id, version, name, categories, description, created_by, created_at)
  VALUES (NEW.id, NEW.version, NEW.name, NEW.categories, NEW.description, COALESCE(NEW.created_by, auth.uid()), NEW.created_at);
  RETURN NEW;
END;
$$;


ALTER FUNCTION public.fee_structure_version_trigger() OWNER TO postgres;

--
-- Name: fix_month_format(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.fix_month_format() RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    AS $_$
DECLARE
  v_updated_count INTEGER := 0;
  v_record RECORD;
  v_new_month TEXT;
  v_month_num TEXT;
BEGIN
  -- ১. Exam Fee - Monthly এর মাস ঠিক করুন (সব একসাথে)
  UPDATE payment_allocations
  SET month = REGEXP_REPLACE(month, '\((\d+)\)', '\1', 'g')
  WHERE category_id IN (SELECT id FROM fee_categories WHERE name ILIKE '%exam%monthly%')
    AND month ~ '\([0-9]+\)';
  
  GET DIAGNOSTICS v_updated_count = ROW_COUNT;
  RAISE NOTICE 'Exam Fee - Monthly updated: % records', v_updated_count;
  
  -- ২. Exam Fee - Semester এর মাস ঠিক করুন
  UPDATE payment_allocations
  SET month = REGEXP_REPLACE(month, '\((\d+)\)', '\1', 'g')
  WHERE category_id IN (SELECT id FROM fee_categories WHERE name ILIKE '%exam%semester%')
    AND month ~ '\([0-9]+\)';
  
  GET DIAGNOSTICS v_updated_count = ROW_COUNT;
  RAISE NOTICE 'Exam Fee - Semester updated: % records', v_updated_count;
  
  -- ৩. সব ভুল ফরম্যাটের মাস আপডেট করুন (যেখানে সংখ্যা ১ ডিজিট)
  UPDATE payment_allocations
  SET month = 
    SUBSTRING(month, 1, 5) || 
    CASE 
      WHEN LENGTH(SUBSTRING(month, 6)) = 1 THEN '0' || SUBSTRING(month, 6)
      WHEN LENGTH(SUBSTRING(month, 6)) = 2 AND SUBSTRING(month, 6, 1) != '0' THEN SUBSTRING(month, 6)
      ELSE SUBSTRING(month, 6)
    END
  WHERE month ~ '^[0-9]{4}-[0-9]{1,2}$'
    AND LENGTH(month) < 7;
  
  GET DIAGNOSTICS v_updated_count = ROW_COUNT;
  RAISE NOTICE 'Single digit months fixed: % records', v_updated_count;
  
  RETURN v_updated_count;
END;
$_$;


ALTER FUNCTION public.fix_month_format() OWNER TO postgres;

--
-- Name: fn_auto_assign_fee_structure(uuid, uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.fn_auto_assign_fee_structure(p_student_id uuid, p_academic_year_id uuid DEFAULT NULL::uuid) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_academic_year_id uuid;
    v_fee_structure_id uuid;
    v_class_id uuid;
    v_existing_assignment_id uuid;
BEGIN
    IF p_academic_year_id IS NULL THEN
        SELECT id INTO v_academic_year_id
        FROM public.academic_years
        WHERE is_current = true
        LIMIT 1;
    ELSE
        v_academic_year_id := p_academic_year_id;
    END IF;

    IF v_academic_year_id IS NULL THEN
        RAISE NOTICE 'No academic year found for student %', p_student_id;
        RETURN NULL;
    END IF;

    SELECT class_id INTO v_class_id
    FROM public.students
    WHERE id = p_student_id;

    IF v_class_id IS NULL THEN
        RAISE NOTICE 'No class found for student %', p_student_id;
        RETURN NULL;
    END IF;

    SELECT id INTO v_fee_structure_id
    FROM public.fee_structures
    WHERE class_id = v_class_id
      AND academic_year_id = v_academic_year_id
      AND is_active = true
    LIMIT 1;

    IF v_fee_structure_id IS NULL THEN
        RAISE NOTICE 'No fee structure found for class % in year %', 
            v_class_id, v_academic_year_id;
        RETURN NULL;
    END IF;

    SELECT id INTO v_existing_assignment_id
    FROM public.fee_student_assignments
    WHERE student_id = p_student_id
      AND academic_year_id = v_academic_year_id
      AND is_active = true
    LIMIT 1;

    IF v_existing_assignment_id IS NOT NULL THEN
        RETURN v_existing_assignment_id;
    END IF;

    INSERT INTO public.fee_student_assignments (
        student_id,
        fee_structure_id,
        academic_year_id,
        assigned_date,
        effective_from,
        effective_to,
        is_active,
        notes
    ) VALUES (
        p_student_id,
        v_fee_structure_id,
        v_academic_year_id,
        CURRENT_DATE,
        COALESCE(
            (SELECT start_date FROM public.academic_years WHERE id = v_academic_year_id),
            CURRENT_DATE
        ),
        (SELECT end_date FROM public.academic_years WHERE id = v_academic_year_id),
        true,
        'Auto-assigned'
    )
    RETURNING id INTO v_existing_assignment_id;

    RETURN v_existing_assignment_id;
END;
$$;


ALTER FUNCTION public.fn_auto_assign_fee_structure(p_student_id uuid, p_academic_year_id uuid) OWNER TO postgres;

--
-- Name: fn_bulk_assign_all_students(uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.fn_bulk_assign_all_students(p_academic_year_id uuid DEFAULT NULL::uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_academic_year_id uuid;
    v_student RECORD;
    v_assigned int := 0;
    v_skipped int := 0;
    v_errors int := 0;
    v_result uuid;
BEGIN
    IF p_academic_year_id IS NULL THEN
        SELECT id INTO v_academic_year_id
        FROM public.academic_years
        WHERE is_current = true
        LIMIT 1;
    ELSE
        v_academic_year_id := p_academic_year_id;
    END IF;

    IF v_academic_year_id IS NULL THEN
        RETURN jsonb_build_object('error', 'No academic year found');
    END IF;

    FOR v_student IN
        SELECT id, name 
        FROM public.students
        WHERE status = 'active'
    LOOP
        BEGIN
            v_result := public.fn_auto_assign_fee_structure(
                v_student.id, 
                v_academic_year_id
            );
            
            IF v_result IS NULL THEN
                v_skipped := v_skipped + 1;
            ELSE
                v_assigned := v_assigned + 1;
            END IF;
        EXCEPTION WHEN OTHERS THEN
            v_errors := v_errors + 1;
            RAISE WARNING 'Failed for student %: %', v_student.name, SQLERRM;
        END;
    END LOOP;

    RETURN jsonb_build_object(
        'academic_year_id', v_academic_year_id,
        'total_assigned', v_assigned,
        'total_skipped', v_skipped,
        'total_errors', v_errors
    );
END;
$$;


ALTER FUNCTION public.fn_bulk_assign_all_students(p_academic_year_id uuid) OWNER TO postgres;

--
-- Name: fn_create_double_entry(character varying, date, uuid, uuid, numeric, boolean, character varying, character varying, text, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.fn_create_double_entry(p_voucher_type character varying, p_voucher_date date, p_financial_account_id uuid, p_counter_account_id uuid, p_amount numeric, p_is_income boolean, p_party_name character varying DEFAULT NULL::character varying, p_reference_no character varying DEFAULT NULL::character varying, p_narration text DEFAULT NULL::text, p_description text DEFAULT NULL::text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
  v_voucher_id uuid;
  v_voucher_no varchar(50);
  v_prefix     varchar(10);
BEGIN
  -- Validation
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'Amount must be positive, got %', p_amount;
  END IF;
  IF p_financial_account_id IS NULL THEN
    RAISE EXCEPTION 'Financial account ID is required';
  END IF;
  IF p_counter_account_id IS NULL THEN
    RAISE EXCEPTION 'Counter account ID is required';
  END IF;

  -- Prefix by type
  v_prefix := CASE p_voucher_type
    WHEN 'receipt'  THEN 'RCPT'
    WHEN 'payment'  THEN 'PAY'
    WHEN 'journal'  THEN 'JV'
    WHEN 'transfer' THEN 'TRF'
    ELSE 'VCH'
  END;

  v_voucher_no := public.fn_generate_voucher_no(v_prefix, p_voucher_date);

  -- Insert voucher header
  INSERT INTO public.vouchers (
    voucher_no, voucher_type, voucher_date,
    financial_account_id, total_amount,
    paid_to_received_from, reference_no, narration
  ) VALUES (
    v_voucher_no, p_voucher_type, p_voucher_date,
    p_financial_account_id, p_amount,
    p_party_name, p_reference_no, p_narration
  ) RETURNING id INTO v_voucher_id;

  -- Insert 2 journal entries
  IF p_is_income THEN
    -- INCOME: Cash DEBIT, Counter CREDIT
    INSERT INTO public.journal_entries (voucher_id, account_id, debit, credit, description)
    VALUES
      (v_voucher_id, p_financial_account_id, p_amount, 0,        COALESCE(p_description, 'Cash received')),
      (v_voucher_id, p_counter_account_id,   0,        p_amount, COALESCE(p_description, 'Income'));
  ELSE
    -- EXPENSE: Counter DEBIT, Cash CREDIT
    INSERT INTO public.journal_entries (voucher_id, account_id, debit, credit, description)
    VALUES
      (v_voucher_id, p_counter_account_id,    p_amount, 0,        COALESCE(p_description, 'Expense')),
      (v_voucher_id, p_financial_account_id, 0,        p_amount, COALESCE(p_description, 'Cash paid'));
  END IF;

  RETURN v_voucher_id;
END;
$$;


ALTER FUNCTION public.fn_create_double_entry(p_voucher_type character varying, p_voucher_date date, p_financial_account_id uuid, p_counter_account_id uuid, p_amount numeric, p_is_income boolean, p_party_name character varying, p_reference_no character varying, p_narration text, p_description text) OWNER TO postgres;

--
-- Name: fn_create_transfer(uuid, uuid, numeric, date, text, character varying); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.fn_create_transfer(p_from_account_id uuid, p_to_account_id uuid, p_amount numeric, p_date date, p_narration text DEFAULT NULL::text, p_reference_no character varying DEFAULT NULL::character varying) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
  v_voucher_id uuid;
  v_voucher_no varchar(50);
BEGIN
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'Transfer amount must be positive';
  END IF;
  IF p_from_account_id IS NULL OR p_to_account_id IS NULL
     OR p_from_account_id = p_to_account_id THEN
    RAISE EXCEPTION 'Invalid from/to accounts';
  END IF;

  v_voucher_no := public.fn_generate_voucher_no('TRF', p_date);

  INSERT INTO public.vouchers (
    voucher_no, voucher_type, voucher_date,
    financial_account_id, total_amount, narration, reference_no
  ) VALUES (
    v_voucher_no, 'transfer', p_date,
    p_from_account_id, p_amount,
    COALESCE(p_narration, 'Fund Transfer'), p_reference_no
  ) RETURNING id INTO v_voucher_id;

  -- Debit destination, Credit source
  INSERT INTO public.journal_entries (voucher_id, account_id, debit, credit, description)
  VALUES
    (v_voucher_id, p_to_account_id,   p_amount, 0,        'Transfer IN'),
    (v_voucher_id, p_from_account_id, 0,        p_amount, 'Transfer OUT');

  RETURN v_voucher_id;
END;
$$;


ALTER FUNCTION public.fn_create_transfer(p_from_account_id uuid, p_to_account_id uuid, p_amount numeric, p_date date, p_narration text, p_reference_no character varying) OWNER TO postgres;

--
-- Name: fn_default_cash_account(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.fn_default_cash_account() RETURNS uuid
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    AS $$
DECLARE
  v_id uuid;
BEGIN
  SELECT id INTO v_id
  FROM public.financial_accounts
  WHERE is_active = true AND type = 'cash'
  ORDER BY created_at ASC
  LIMIT 1;

  -- Fallback: any active account
  IF v_id IS NULL THEN
    SELECT id INTO v_id
    FROM public.financial_accounts
    WHERE is_active = true
    ORDER BY created_at ASC
    LIMIT 1;
  END IF;

  RETURN v_id;
END;
$$;


ALTER FUNCTION public.fn_default_cash_account() OWNER TO postgres;

--
-- Name: fn_generate_voucher_no(character varying, date); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.fn_generate_voucher_no(p_prefix character varying, p_date date DEFAULT CURRENT_DATE) RETURNS character varying
    LANGUAGE plpgsql
    AS $$
DECLARE
  v_no      varchar(50);
  v_attempt int := 0;
BEGIN
  LOOP
    v_attempt := v_attempt + 1;
    v_no := p_prefix || '-' || TO_CHAR(p_date, 'YYMMDD') || '-' ||
            LPAD(FLOOR(RANDOM() * 99999)::text, 5, '0');
    EXIT WHEN NOT EXISTS (SELECT 1 FROM public.vouchers WHERE voucher_no = v_no);
    EXIT WHEN v_attempt >= 20;
  END LOOP;
  RETURN v_no;
END;
$$;


ALTER FUNCTION public.fn_generate_voucher_no(p_prefix character varying, p_date date) OWNER TO postgres;

--
-- Name: fn_recalc_account_balance(uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.fn_recalc_account_balance(p_account_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
  IF p_account_id IS NULL THEN
    RETURN;
  END IF;

  UPDATE public.financial_accounts
  SET current_balance = COALESCE((
    SELECT SUM(
      CASE 
        WHEN ft.type = 'income'  THEN ft.amount
        WHEN ft.type = 'expense' THEN -ft.amount
        ELSE 0
      END
    )
    FROM public.finance_transactions ft
    WHERE ft.account_id = p_account_id
  ), 0),
  updated_at = NOW()
  WHERE id = p_account_id;
END;
$$;


ALTER FUNCTION public.fn_recalc_account_balance(p_account_id uuid) OWNER TO postgres;

--
-- Name: fn_seed_system_account(character varying, character varying, boolean); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.fn_seed_system_account(p_name character varying, p_account_category character varying, p_is_balance_sheet boolean DEFAULT false) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE v_id uuid;
BEGIN
  SELECT id INTO v_id FROM public.financial_accounts
  WHERE account_name = p_name LIMIT 1;

  IF v_id IS NULL THEN
    INSERT INTO public.financial_accounts (
      account_name, type, current_balance,
      is_active, account_category, is_balance_sheet, updated_at
    ) VALUES (
      p_name, 'cash', 0,
      true, p_account_category, p_is_balance_sheet, NOW()
    ) RETURNING id INTO v_id;
  END IF;
  RETURN v_id;
END;
$$;


ALTER FUNCTION public.fn_seed_system_account(p_name character varying, p_account_category character varying, p_is_balance_sheet boolean) OWNER TO postgres;

--
-- Name: fn_system_account(character varying); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.fn_system_account(p_name character varying) RETURNS uuid
    LANGUAGE sql STABLE
    AS $$
  SELECT id FROM public.financial_accounts WHERE account_name = p_name LIMIT 1;
$$;


ALTER FUNCTION public.fn_system_account(p_name character varying) OWNER TO postgres;

--
-- Name: fn_validate_voucher_balance(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.fn_validate_voucher_balance() RETURNS TABLE(voucher_id uuid, voucher_no character varying, total_debit numeric, total_credit numeric, imbalance numeric)
    LANGUAGE sql STABLE
    AS $$
  SELECT
    v.id,
    v.voucher_no,
    COALESCE(SUM(je.debit),0),
    COALESCE(SUM(je.credit),0),
    COALESCE(SUM(je.debit),0) - COALESCE(SUM(je.credit),0)
  FROM public.vouchers v
  LEFT JOIN public.journal_entries je ON je.voucher_id=v.id
  GROUP BY v.id, v.voucher_no
  HAVING COALESCE(SUM(je.debit),0) <> COALESCE(SUM(je.credit),0);
$$;


ALTER FUNCTION public.fn_validate_voucher_balance() OWNER TO postgres;

--
-- Name: format_month_display(text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.format_month_display(p_month text) RETURNS text
    LANGUAGE plpgsql IMMUTABLE
    AS $_$
DECLARE
  v_year TEXT;
  v_month_num INTEGER;
BEGIN
  IF p_month IS NULL OR p_month = '' OR p_month = 'null' THEN
    RETURN '—';
  END IF;
  
  -- 'YYYY-MM' ফরম্যাট চেক করুন
  IF p_month ~ '^\d{4}-\d{1,2}$' THEN
    v_year := SPLIT_PART(p_month, '-', 1);
    v_month_num := SPLIT_PART(p_month, '-', 2)::INTEGER;
    
    RETURN TO_CHAR(
      (v_year || '-' || LPAD(v_month_num::TEXT, 2, '0') || '-01')::DATE, 
      'Month YYYY'
    );
  END IF;
  
  -- যদি ইতিমধ্যেই মাসের নাম হয়
  RETURN p_month;
END;
$_$;


ALTER FUNCTION public.format_month_display(p_month text) OWNER TO postgres;

--
-- Name: generate_dues_from_structure(uuid, uuid, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.generate_dues_from_structure(p_student_id uuid, p_academic_year_id uuid, p_up_to_month text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_result jsonb := '[]'::jsonb;
    v_structure_id uuid;
    v_category RECORD;
    v_month_num int;
    v_up_to_month_num int;
    v_up_to_year int;
    v_month_date date;
    v_month text;
    v_expected numeric := 0;
    v_paid numeric := 0;
    v_due numeric := 0;
    v_discount_amount numeric := 0;
    v_academic_year RECORD;
    v_current_month int := EXTRACT(MONTH FROM CURRENT_DATE);
    v_current_year int := EXTRACT(YEAR FROM CURRENT_DATE);
    v_processed int := 0;
    v_student RECORD;
    v_start_month_date date;
    v_end_month_date date;
    v_discount RECORD;
    v_advance_adjust_result jsonb;
BEGIN
    SELECT * INTO v_academic_year
    FROM public.academic_years
    WHERE id = p_academic_year_id;

    IF v_academic_year IS NULL THEN
        RETURN jsonb_build_object('error', 'Academic year not found');
    END IF;

    v_start_month_date := date_trunc('month', v_academic_year.start_date)::date;

    v_up_to_year := SPLIT_PART(p_up_to_month, '-', 1)::int;
    v_up_to_month_num := SPLIT_PART(p_up_to_month, '-', 2)::int;
    v_end_month_date := (v_up_to_year || '-' || LPAD(v_up_to_month_num::text, 2, '0') || '-01')::date;

    SELECT s.id, s.class_id, s.section_id
    INTO v_student
    FROM public.students s
    WHERE s.id = p_student_id;

    SELECT fee_structure_id INTO v_structure_id
    FROM public.fee_student_assignments
    WHERE student_id = p_student_id
      AND academic_year_id = p_academic_year_id
      AND is_active = TRUE
    LIMIT 1;

    IF v_structure_id IS NULL THEN
        RETURN jsonb_build_object('error', 'No active fee structure');
    END IF;

    v_month_date := v_start_month_date;
    WHILE v_month_date <= v_end_month_date
    LOOP
        v_month := TO_CHAR(v_month_date, 'YYYY-MM');
        v_month_num := EXTRACT(MONTH FROM v_month_date)::int;

        FOR v_category IN
            SELECT 
                fsi.category_id,
                fc.name,
                fc.frequency,
                fc.custom_schedule,
                fc.due_day,
                fsi.amount
            FROM public.fee_structure_items fsi
            JOIN public.fee_categories fc ON fc.id = fsi.category_id
            WHERE fsi.fee_structure_id = v_structure_id
              AND fc.is_active = TRUE
        LOOP
            v_expected := 0;

            -- Monthly
            IF v_category.frequency = 'monthly' THEN
                v_expected := v_category.amount;

            -- Custom
            ELSIF v_category.frequency = 'custom' THEN
                IF v_category.custom_schedule IS NOT NULL 
                   AND v_category.custom_schedule ? 'months'
                   AND EXISTS (
                       SELECT 1 
                       FROM jsonb_array_elements_text(v_category.custom_schedule->'months') m
                       WHERE m::int = v_month_num
                   ) 
                THEN
                    IF v_category.custom_schedule ? 'amount_per_month' THEN
                        v_expected := (v_category.custom_schedule->>'amount_per_month')::numeric;
                    ELSE
                        v_expected := v_category.amount;
                    END IF;
                END IF;

            -- One Time
            ELSIF v_category.frequency = 'one_time' THEN
                IF v_month_date = v_start_month_date THEN
                    v_expected := v_category.amount;
                END IF;

            -- Yearly
            ELSIF v_category.frequency = 'yearly' THEN
                IF v_month_date = v_start_month_date THEN
                    v_expected := v_category.amount;
                END IF;

            -- Quarterly
            ELSIF v_category.frequency = 'quarterly' THEN
                IF v_month_num IN (1,4,7,10) THEN
                    v_expected := v_category.amount;
                END IF;
            END IF;

            IF v_expected = 0 THEN
                CONTINUE;
            END IF;

            v_discount_amount := 0;

            FOR v_discount IN
                SELECT * FROM public.fee_discounts fd
                WHERE fd.is_active = TRUE
                  AND (fd.valid_from IS NULL OR fd.valid_from <= v_month_date)
                  AND (fd.valid_to IS NULL OR fd.valid_to >= v_month_date)
                  AND (
                      fd.scope_type = 'all'
                      OR (fd.scope_type = 'class' AND fd.scope_class_id = v_student.class_id)
                      OR (fd.scope_type = 'section' AND fd.scope_section_id = v_student.section_id)
                      OR (fd.scope_type = 'student' AND v_student.id = ANY(fd.scope_student_ids))
                  )
                  AND (
                      fd.applicable_categories = '[]'::jsonb
                      OR fd.applicable_categories @> to_jsonb(ARRAY[v_category.category_id::text])
                      OR fd.applicable_categories @> to_jsonb(ARRAY[v_category.name])
                  )
            LOOP
                IF v_discount.type = 'percentage' THEN
                    v_discount_amount := v_discount_amount + (v_expected * v_discount.value / 100);
                ELSE
                    v_discount_amount := v_discount_amount + v_discount.value;
                END IF;
            END LOOP;

            IF v_discount_amount > v_expected THEN
                v_discount_amount := v_expected;
            END IF;

            v_paid := 0;
            v_due := GREATEST(0, v_expected - v_discount_amount - v_paid);

            INSERT INTO public.student_fee_dues (
                student_id,
                category_id,
                academic_year_id,
                month,
                expected_amount,
                paid_amount,
                due_amount,
                discount_amount,
                due_date,
                is_advance,
                status,
                created_at,
                updated_at
            ) VALUES (
                p_student_id,
                v_category.category_id,
                p_academic_year_id,
                v_month,
                v_expected,
                v_paid,
                v_due,
                v_discount_amount,
                (v_month_date + (COALESCE(v_category.due_day, 15) - 1)),
                (EXTRACT(YEAR FROM v_month_date)::int > v_current_year) OR 
                    (EXTRACT(YEAR FROM v_month_date)::int = v_current_year 
                     AND v_month_num > v_current_month),
                CASE 
                    WHEN v_due <= 0 THEN 'paid'
                    WHEN v_paid > 0 THEN 'partial'
                    WHEN v_month_date < CURRENT_DATE THEN 'overdue'
                    ELSE 'pending'
                END,
                NOW(),
                NOW()
            )
            ON CONFLICT (student_id, category_id, month, academic_year_id) 
            DO UPDATE SET
                expected_amount = EXCLUDED.expected_amount,
                discount_amount = EXCLUDED.discount_amount,
                due_date = EXCLUDED.due_date,
                is_advance = EXCLUDED.is_advance,
                updated_at = NOW();

            v_result := v_result || jsonb_build_object(
                'month', v_month,
                'category', v_category.name,
                'expected', v_expected,
                'discount', v_discount_amount,
                'paid', v_paid,
                'due', v_due
            );
            v_processed := v_processed + 1;
        END LOOP;

        v_month_date := v_month_date + INTERVAL '1 month';
    END LOOP;

    -- ══════════════════════════════════════════════════════════════
    -- 🆕 AUTO-ADJUST CARRY FORWARD ADVANCE
    -- If there's pending carry forward for this student,
    -- apply it to newly generated dues in same category
    -- ══════════════════════════════════════════════════════════════
    SELECT public.adjust_advance_on_new_dues(p_student_id, p_academic_year_id)
    INTO v_advance_adjust_result;

    RETURN jsonb_build_object(
        'student_id', p_student_id,
        'processed_entries', v_processed,
        'advance_adjustment', v_advance_adjust_result,
        'details', v_result
    );
END;
$$;


ALTER FUNCTION public.generate_dues_from_structure(p_student_id uuid, p_academic_year_id uuid, p_up_to_month text) OWNER TO postgres;

--
-- Name: generate_monthly_dues_for_all(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.generate_monthly_dues_for_all() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_current_month TEXT;
    v_student RECORD;
    v_processed INT := 0;
    v_skipped INT := 0;
    v_errors JSONB := '[]'::JSONB;
BEGIN
    v_current_month := TO_CHAR(CURRENT_DATE, 'YYYY-MM');
    
    FOR v_student IN 
        SELECT s.id, s.student_id, s.name, s.academic_year_id
        FROM public.students s
        WHERE s.status = 'active'
          AND s.academic_year_id IS NOT NULL
    LOOP
        BEGIN
            -- প্রতিটি ছাত্রের নিজস্ব শিক্ষাবর্ষ ব্যবহার
            PERFORM public.generate_dues_from_structure(
                v_student.id,
                v_student.academic_year_id,
                v_current_month
            );
            v_processed := v_processed + 1;
        EXCEPTION WHEN OTHERS THEN
            v_errors := v_errors || jsonb_build_object(
                'student_id', v_student.student_id,
                'name', v_student.name,
                'error', SQLERRM
            );
        END;
    END LOOP;
    
    RETURN jsonb_build_object(
        'month', v_current_month,
        'processed', v_processed,
        'skipped', v_skipped,
        'errors', v_errors
    );
END;
$$;


ALTER FUNCTION public.generate_monthly_dues_for_all() OWNER TO postgres;

--
-- Name: generate_monthly_invoices(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.generate_monthly_invoices() RETURNS TABLE(total_generated integer, total_skipped integer, message text)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_current_month INT := EXTRACT(MONTH FROM CURRENT_DATE);
    v_current_year INT := EXTRACT(YEAR FROM CURRENT_DATE);
    v_count_generated INT := 0;
    v_count_skipped INT := 0;
    v_student RECORD;
BEGIN
    FOR v_student IN
        SELECT 
            s.id AS student_id,
            s.class_id,
            fsa.academic_year_id,
            fs.total_amount,
            fsa.fee_structure_id,
            s.name AS student_name
        FROM students s
        JOIN fee_student_assignments fsa ON fsa.student_id = s.id
        JOIN fee_structures fs ON fs.id = fsa.fee_structure_id
        WHERE fsa.is_active = true
          AND s.status = 'active'
    LOOP
        -- চেক করা আগের মাসের ইনভয়েস আছে কিনা
        IF NOT EXISTS (
            SELECT 1 FROM fee_invoices
            WHERE student_id = v_student.student_id
              AND month = v_current_month
              AND EXTRACT(YEAR FROM created_at) = v_current_year
        ) THEN
            -- নতুন ইনভয়েস তৈরি
            INSERT INTO fee_invoices (
                student_id,
                academic_year_id,
                month,
                amount,
                total,
                paid_amount,
                due_amount,
                status,
                due_date,
                created_at,
                updated_at
            ) VALUES (
                v_student.student_id,
                v_student.academic_year_id,
                v_current_month,
                COALESCE(v_student.total_amount, 0),
                COALESCE(v_student.total_amount, 0),
                0,
                COALESCE(v_student.total_amount, 0),
                'pending',
                CURRENT_DATE + INTERVAL '15 days',
                NOW(),
                NOW()
            );
            
            v_count_generated := v_count_generated + 1;
        ELSE
            v_count_skipped := v_count_skipped + 1;
        END IF;
    END LOOP;
    
    RETURN QUERY SELECT 
        v_count_generated,
        v_count_skipped,
        format('Generated %s invoices, Skipped %s (already exist)', 
               v_count_generated, v_count_skipped)::TEXT;
END;
$$;


ALTER FUNCTION public.generate_monthly_invoices() OWNER TO postgres;

--
-- Name: generate_monthly_salary_balances(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.generate_monthly_salary_balances() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
  v_current_month int := EXTRACT(MONTH FROM CURRENT_DATE)::int;
  v_current_year int := EXTRACT(YEAR FROM CURRENT_DATE)::int;
  v_month_str text;
  v_r record;
  v_calc record;
  v_due_date date;
  v_created int := 0;
  v_skipped int := 0;
  v_errors jsonb := '[]'::jsonb;
  v_prev_advance numeric := 0;
  v_net_after_advance numeric := 0;
BEGIN
  v_month_str := CASE v_current_month
    WHEN 1  THEN 'January'   WHEN 2  THEN 'February'
    WHEN 3  THEN 'March'     WHEN 4  THEN 'April'
    WHEN 5  THEN 'May'       WHEN 6  THEN 'June'
    WHEN 7  THEN 'July'      WHEN 8  THEN 'August'
    WHEN 9  THEN 'September' WHEN 10 THEN 'October'
    WHEN 11 THEN 'November'  WHEN 12 THEN 'December'
  END;

  v_due_date := (make_date(v_current_year, v_current_month, 1) 
                 + INTERVAL '1 month')::date;

  FOR v_r IN
    SELECT id, name FROM public.staff
    WHERE status IN ('active', 'on_leave')
      AND salary_category_id IS NOT NULL
  LOOP
    BEGIN
      -- Get calculated salary (business-rule applied)
      SELECT * INTO v_calc
      FROM public.calculate_staff_salary(v_r.id, v_current_month, v_current_year);

      IF v_calc.is_blocked THEN
        v_skipped := v_skipped + 1;
        CONTINUE;
      END IF;

      -- Skip if already exists
      IF EXISTS (
        SELECT 1 FROM public.salary_balances
        WHERE staff_id = v_r.id 
          AND month = v_month_str
          AND year = v_current_year
      ) THEN
        v_skipped := v_skipped + 1;
        CONTINUE;
      END IF;

      -- ✅ NEW: Check previous months' overpayment (advance)
      -- Uses month_order CASE for correct chronological comparison
      SELECT COALESCE(SUM(paid_amount - expected_salary), 0)
      INTO v_prev_advance
      FROM public.salary_balances
      WHERE staff_id = v_r.id
        AND paid_amount > expected_salary
        AND (
          (year < v_current_year)
          OR (
            year = v_current_year 
            AND CASE month
                  WHEN 'January'   THEN 1  WHEN 'February' THEN 2
                  WHEN 'March'     THEN 3  WHEN 'April'    THEN 4
                  WHEN 'May'       THEN 5  WHEN 'June'     THEN 6
                  WHEN 'July'      THEN 7  WHEN 'August'   THEN 8
                  WHEN 'September' THEN 9  WHEN 'October'  THEN 10
                  WHEN 'November'  THEN 11 WHEN 'December' THEN 12
                  ELSE 0
                END < v_current_month
          )
        );

      -- Adjust net salary for advance
      v_net_after_advance := GREATEST(0, v_calc.net_salary - v_prev_advance);

      -- Insert pending salary balance with advance adjustment
      INSERT INTO public.salary_balances (
        staff_id, month, year,
        expected_salary, paid_amount, due_amount, balance,
        status, due_date, updated_at
      ) VALUES (
        v_r.id, v_month_str, v_current_year,
        v_net_after_advance,
        0, v_net_after_advance, v_net_after_advance,
        'pending', v_due_date, NOW()
      );

      v_created := v_created + 1;

    EXCEPTION WHEN OTHERS THEN
      v_errors := v_errors || jsonb_build_object(
        'staff_id', v_r.id,
        'staff_name', v_r.name,
        'error', SQLERRM
      );
    END;
  END LOOP;

  RETURN jsonb_build_object(
    'success', true,
    'month', v_month_str,
    'year', v_current_year,
    'due_date', v_due_date,
    'created', v_created,
    'skipped', v_skipped,
    'errors_count', jsonb_array_length(v_errors),
    'errors', v_errors
  );
END;
$$;


ALTER FUNCTION public.generate_monthly_salary_balances() OWNER TO postgres;

--
-- Name: generate_one_time_fees_on_admission(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.generate_one_time_fees_on_admission() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_structure_id UUID;
    v_category RECORD;
    v_month_str TEXT;
BEGIN
-- শিক্ষাবর্ষের ফি স্ট্রাকচার নিন
    SELECT id INTO v_structure_id
    FROM public.fee_structures
    WHERE class_id = NEW.class_id
      AND academic_year_id = NEW.academic_year_id
      AND is_active = true
    LIMIT 1;

    IF v_structure_id IS NULL THEN
        RETURN NEW;
    END IF;

    -- শুধু one_time ক্যাটাগরি
    FOR v_category IN 
        SELECT fsi.category_id, fsi.amount, fc.name
        FROM public.fee_structure_items fsi
        JOIN public.fee_categories fc ON fc.id = fsi.category_id
        WHERE fsi.fee_structure_id = v_structure_id
          AND fc.frequency = 'one_time'
    LOOP
        v_month_str := TO_CHAR(COALESCE(NEW.admission_date, CURRENT_DATE), 'YYYY-MM');

        INSERT INTO public.student_fee_dues (
            student_id, category_id, academic_year_id, month,
            expected_amount, paid_amount, due_amount,
            status, due_date, is_advance, created_at, updated_at
        ) VALUES (
            NEW.id, v_category.category_id, NEW.academic_year_id, v_month_str,
            v_category.amount, 0, v_category.amount,
            'pending', COALESCE(NEW.admission_date, CURRENT_DATE),
            false, NOW(), NOW()
        )
        ON CONFLICT (student_id, category_id, month, academic_year_id) DO NOTHING;
    END LOOP;

    RETURN NEW;
END;
$$;


ALTER FUNCTION public.generate_one_time_fees_on_admission() OWNER TO postgres;

--
-- Name: generate_receipt_number(character varying); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.generate_receipt_number(p_prefix character varying DEFAULT 'P'::character varying) RETURNS character varying
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
  v_receipt_no VARCHAR(20);
  v_attempt INTEGER := 0;
  v_max_attempts INTEGER := 20;
BEGIN
  -- Loop for uniqueness
  FOR v_attempt IN 1..v_max_attempts LOOP
    -- Simple format: YYMMDD-PREFIX-RANDOM
    -- e.g., 260913-P-12345 = 14 chars
    v_receipt_no := 
      TO_CHAR(CURRENT_DATE, 'YYMMDD') || '-' || 
      LEFT(p_prefix, 3) || '-' || 
      LPAD(FLOOR(RANDOM() * 1000000)::TEXT, 6, '0');
    
    -- Hard truncation to 20 chars (safety)
    v_receipt_no := LEFT(v_receipt_no, 20);
    
    -- Check uniqueness
    IF NOT EXISTS (SELECT 1 FROM public.fee_payments WHERE receipt_no = v_receipt_no) THEN
      RETURN v_receipt_no;
    END IF;
  END LOOP;
  
  -- Ultimate fallback: microsecond-based
  v_receipt_no := TO_CHAR(CURRENT_DATE, 'YYMMDD') || '-' ||
                  LPAD((EXTRACT(EPOCH FROM CLOCK_TIMESTAMP())::BIGINT % 100000000000)::TEXT, 12, '0');
  
  v_receipt_no := LEFT(v_receipt_no, 20);
  RETURN v_receipt_no;
END;
$$;


ALTER FUNCTION public.generate_receipt_number(p_prefix character varying) OWNER TO postgres;

--
-- Name: generate_section_results(uuid, uuid, uuid, uuid[]); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.generate_section_results(p_term_id uuid, p_class_id uuid, p_section_id uuid, p_subject_ids uuid[] DEFAULT NULL::uuid[]) RETURNS TABLE(success boolean, message text, students_processed integer, subjects_processed integer, errors jsonb)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_academic_year_id UUID;
    v_total_students INTEGER;
    v_subject_ids UUID[];
    v_student RECORD;
    v_subject RECORD;
    v_total_marks NUMERIC;
    v_total_full_marks NUMERIC;
    v_percentage NUMERIC;
    v_grade RECORD;
    v_failed_subjects JSONB;
    v_has_failed_compulsory BOOLEAN;
    v_processed_count INTEGER := 0;
    v_error_count INTEGER := 0;
    v_errors JSONB := '[]'::JSONB;
BEGIN
    -- Get academic year from term
    SELECT academic_year_id INTO v_academic_year_id 
    FROM public.exam_terms WHERE id = p_term_id;
    
    IF v_academic_year_id IS NULL THEN
        RETURN QUERY SELECT FALSE, 'Invalid term ID'::TEXT, 0, 0, '[]'::JSONB;
        RETURN;
    END IF;
    
    -- Get total students count
    SELECT COUNT(*) INTO v_total_students
    FROM public.students
    WHERE class_id = p_class_id 
        AND section_id = p_section_id
        AND status = 'active';
    
    IF v_total_students = 0 THEN
        RETURN QUERY SELECT FALSE, 'No students found in this section'::TEXT, 0, 0, '[]'::JSONB;
        RETURN;
    END IF;
    
    -- Get subject IDs to process
    IF p_subject_ids IS NULL OR array_length(p_subject_ids, 1) = 0 THEN
        SELECT ARRAY_AGG(es.id) INTO v_subject_ids
        FROM public.exam_subjects es
        WHERE es.term_id = p_term_id AND es.class_id = p_class_id;
    ELSE
        v_subject_ids := p_subject_ids;
    END IF;
    
    IF v_subject_ids IS NULL OR array_length(v_subject_ids, 1) = 0 THEN
        RETURN QUERY SELECT FALSE, 'No subjects found'::TEXT, 0, 0, '[]'::JSONB;
        RETURN;
    END IF;
    
    -- Update term status
    UPDATE public.exam_terms SET result_status = 'generating' WHERE id = p_term_id;
    
    -- Process each subject
    FOR v_subject IN 
        SELECT es.id, s.name as subject_name
        FROM public.exam_subjects es
        JOIN public.subjects s ON s.id = es.subject_id
        WHERE es.id = ANY(v_subject_ids)
    LOOP
        -- Process all students
        FOR v_student IN 
            SELECT s.id, s.name
            FROM public.students s
            WHERE s.class_id = p_class_id 
                AND s.section_id = p_section_id
                AND s.status = 'active'
        LOOP
            BEGIN
                -- Calculate overall results for this student
                WITH subject_results AS (
                    SELECT 
                        COALESCE(smn.marks_obtained, 0) as marks_obtained,
                        es.full_marks,
                        es.pass_marks,
                        es.subject_type,
                        s2.name as subject_name,
                        s2.id as subject_id
                    FROM public.student_marks_new smn
                    JOIN public.exam_subjects es ON es.id = smn.exam_subject_id
                    JOIN public.subjects s2 ON s2.id = es.subject_id
                    WHERE smn.student_id = v_student.id
                        AND smn.term_id = p_term_id
                        AND smn.entry_status = 'locked'
                ),
                total_calc AS (
                    SELECT 
                        COALESCE(SUM(marks_obtained), 0) as total_marks,
                        COALESCE(SUM(full_marks), 0) as total_full
                    FROM subject_results
                ),
                failed_calc AS (
                    SELECT 
                        JSONB_AGG(
                            JSONB_BUILD_OBJECT(
                                'subject_id', subject_id,
                                'subject_name', subject_name,
                                'subject_type', subject_type,
                                'marks_obtained', marks_obtained,
                                'pass_marks', pass_marks
                            )
                        ) FILTER (WHERE marks_obtained < pass_marks) as failed_subjects,
                        BOOL_OR(subject_type = 'compulsory' AND marks_obtained < pass_marks) as has_failed_compulsory
                    FROM subject_results
                )
                SELECT 
                    tc.total_marks,
                    tc.total_full,
                    COALESCE(fc.failed_subjects, '[]'::JSONB),
                    COALESCE(fc.has_failed_compulsory, FALSE)
                INTO v_total_marks, v_total_full_marks, v_failed_subjects, v_has_failed_compulsory
                FROM total_calc tc
                CROSS JOIN failed_calc fc;
                
                -- Calculate overall percentage and grade
                IF v_total_full_marks > 0 THEN
                    v_percentage := (v_total_marks / v_total_full_marks) * 100;
                ELSE
                    v_percentage := 0;
                END IF;
                
                -- Get grade
                SELECT grade_name, grade_point INTO v_grade
                FROM public.get_grade_from_percentage(v_percentage, v_academic_year_id);
                
                -- Insert or update compiled_results (without pass_fail_status)
                INSERT INTO public.compiled_results (
                    student_id, term_id, academic_year_id,
                    total_marks_obtained, total_full_marks, percentage,
                    gpa, letter_grade, result_status,
                    failed_subjects, has_failed_compulsory,
                    updated_at
                ) VALUES (
                    v_student.id, p_term_id, v_academic_year_id,
                    v_total_marks, v_total_full_marks, v_percentage,
                    v_grade.grade_point, v_grade.grade_name, 'generated',
                    v_failed_subjects, v_has_failed_compulsory,
                    NOW()
                ) ON CONFLICT (student_id, term_id) DO UPDATE SET
                    total_marks_obtained = EXCLUDED.total_marks_obtained,
                    total_full_marks = EXCLUDED.total_full_marks,
                    percentage = EXCLUDED.percentage,
                    gpa = EXCLUDED.gpa,
                    letter_grade = EXCLUDED.letter_grade,
                    result_status = EXCLUDED.result_status,
                    failed_subjects = EXCLUDED.failed_subjects,
                    has_failed_compulsory = EXCLUDED.has_failed_compulsory,
                    updated_at = EXCLUDED.updated_at;
                
                v_processed_count := v_processed_count + 1;
                
            EXCEPTION WHEN OTHERS THEN
                v_error_count := v_error_count + 1;
                v_errors := v_errors || JSONB_BUILD_OBJECT(
                    'student', v_student.name,
                    'subject', v_subject.subject_name,
                    'error', SQLERRM
                );
            END;
        END LOOP;
    END LOOP;
    
    -- Calculate positions after all subjects processed
    PERFORM public.calculate_positions(p_term_id);
    
    -- Update final status
    IF v_error_count > 0 THEN
        UPDATE public.exam_terms SET result_status = 'generated_with_errors' WHERE id = p_term_id;
        RETURN QUERY SELECT 
            FALSE, 
            format('Completed with %s errors', v_error_count)::TEXT,
            v_processed_count,
            array_length(v_subject_ids, 1),
            v_errors;
    ELSE
        UPDATE public.exam_terms SET result_status = 'generated' WHERE id = p_term_id;
        RETURN QUERY SELECT 
            TRUE, 
            'Successfully generated results'::TEXT,
            v_processed_count,
            array_length(v_subject_ids, 1),
            '[]'::JSONB;
    END IF;
    
    RETURN;
END;
$$;


ALTER FUNCTION public.generate_section_results(p_term_id uuid, p_class_id uuid, p_section_id uuid, p_subject_ids uuid[]) OWNER TO postgres;

--
-- Name: generate_student_id(character varying, integer); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.generate_student_id(p_class_name character varying, p_academic_year integer) RETURNS character varying
    LANGUAGE plpgsql SECURITY DEFINER
    AS $_$
DECLARE
  v_class_initial VARCHAR(2);
  v_prefix VARCHAR(20);
  v_last_serial INTEGER;
  v_new_serial INTEGER;
  v_student_id VARCHAR(20);
BEGIN
  -- Get class initial
  v_class_initial := UPPER(LEFT(p_class_name, 1));
  
  -- Create prefix
  v_prefix := p_academic_year || '-' || v_class_initial || '-';
  
  -- Get last serial number
  SELECT COALESCE(MAX(CAST(SUBSTRING(student_id FROM '(\d+)$') AS INTEGER)), 0)
  INTO v_last_serial
  FROM public.students
  WHERE student_id LIKE v_prefix || '%';
  
  -- Generate new serial
  v_new_serial := v_last_serial + 1;
  
  -- Create student ID
  v_student_id := v_prefix || LPAD(v_new_serial::TEXT, 3, '0');
  
  RETURN v_student_id;
END;
$_$;


ALTER FUNCTION public.generate_student_id(p_class_name character varying, p_academic_year integer) OWNER TO postgres;

--
-- Name: generate_student_monthly_dues(uuid, uuid, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.generate_student_monthly_dues(p_student_id uuid, p_academic_year_id uuid, p_up_to_month text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_current_month TEXT;
    v_start_month TEXT;
    v_month TEXT;
    v_result JSONB := '[]'::JSONB;
    v_academic_year RECORD;
    v_target_month INT;
    v_target_year INT;
    v_current_year INT := EXTRACT(YEAR FROM CURRENT_DATE);
    v_current_month_num INT := EXTRACT(MONTH FROM CURRENT_DATE);
    v_up_to_month_num INT;
    v_up_to_year INT;
    v_month_date DATE;
    v_month_record RECORD;
    v_processed_months INT := 0;
BEGIN
    -- Get academic year details
    SELECT * INTO v_academic_year
    FROM public.academic_years
    WHERE id = p_academic_year_id;
    
    IF v_academic_year IS NULL THEN
        RAISE EXCEPTION 'Academic year not found';
    END IF;
    
    -- Parse up_to_month
    v_up_to_year := SPLIT_PART(p_up_to_month, '-', 1)::INT;
    v_up_to_month_num := SPLIT_PART(p_up_to_month, '-', 2)::INT;
    
    -- Start from academic year start date
    v_start_month := TO_CHAR(v_academic_year.start_date, 'YYYY-MM');
    
    -- Loop through each month from start to up_to_month
    v_month_date := v_academic_year.start_date;
    WHILE v_month_date <= (v_up_to_year || '-' || LPAD(v_up_to_month_num::TEXT, 2, '0') || '-01')::DATE
    LOOP
        v_month := TO_CHAR(v_month_date, 'YYYY-MM');
        
        -- Calculate due for this month
        SELECT * INTO v_month_record
        FROM public.calculate_monthly_fee_due(
            p_student_id,
            p_academic_year_id,
            v_month
        );
        
        IF v_month_record IS NOT NULL THEN
            v_result := v_result || jsonb_build_object(
                'month', v_month,
                'total_expected', v_month_record.total_expected,
                'total_paid', v_month_record.total_paid,
                'total_due', v_month_record.total_due,
                'is_advance', v_month_record.is_advance
            );
            v_processed_months := v_processed_months + 1;
        END IF;
        
        -- Move to next month
        v_month_date := v_month_date + INTERVAL '1 month';
    END LOOP;
    
    RETURN jsonb_build_object(
        'student_id', p_student_id,
        'processed_months', v_processed_months,
        'details', v_result
    );
END;
$$;


ALTER FUNCTION public.generate_student_monthly_dues(p_student_id uuid, p_academic_year_id uuid, p_up_to_month text) OWNER TO postgres;

--
-- Name: generate_term_result(uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.generate_term_result(p_term_id uuid) RETURNS TABLE(processed_students integer, passed_count integer, failed_count integer)
    LANGUAGE plpgsql
    AS $$
DECLARE
    rec RECORD;

    v_total_marks NUMERIC;
    v_total_full_marks NUMERIC;

    v_percentage NUMERIC;
    v_grade RECORD;

    v_has_failed_compulsory BOOLEAN;

    v_optional_bonus NUMERIC;
    v_final_gpa NUMERIC;

    v_passed INT := 0;
    v_failed INT := 0;

BEGIN

FOR rec IN
(
    SELECT DISTINCT student_id
    FROM student_marks_new
    WHERE term_id = p_term_id
)
LOOP

    ------------------------------------------------------------
    -- 1. COMPULSORY TOTAL ONLY
    ------------------------------------------------------------
    SELECT
        COALESCE(SUM(sm.marks_obtained),0),
        COALESCE(SUM(es.full_marks),0)
    INTO v_total_marks, v_total_full_marks
    FROM student_marks_new sm
    JOIN exam_subjects es ON es.subject_id = sm.subject_id
    WHERE sm.term_id = p_term_id
      AND sm.student_id = rec.student_id
      AND es.subject_type = 'compulsory';

    ------------------------------------------------------------
    -- 2. FAIL CHECK (<33 any compulsory)
    ------------------------------------------------------------
    SELECT EXISTS (
        SELECT 1
        FROM student_marks_new sm
        JOIN exam_subjects es ON es.subject_id = sm.subject_id
        WHERE sm.term_id = p_term_id
          AND sm.student_id = rec.student_id
          AND es.subject_type = 'compulsory'
          AND sm.marks_obtained < es.pass_marks
    )
    INTO v_has_failed_compulsory;

    ------------------------------------------------------------
    -- 3. PERCENTAGE
    ------------------------------------------------------------
    IF v_total_full_marks = 0 THEN
        v_percentage := 0;
    ELSE
        v_percentage := (v_total_marks / v_total_full_marks) * 100;
    END IF;

    ------------------------------------------------------------
    -- 4. GRADE FROM grading_rules
    ------------------------------------------------------------
    SELECT *
    INTO v_grade
    FROM grading_rules
    WHERE v_percentage BETWEEN min_mark AND max_mark
      AND is_active = TRUE
    LIMIT 1;

    ------------------------------------------------------------
    -- 5. OPTIONAL BONUS (FIXED)
    ------------------------------------------------------------
    SELECT COALESCE(SUM(
        CASE
            WHEN sm.marks_obtained >= 33 THEN 0.2
            ELSE 0
        END
    ),0)
    INTO v_optional_bonus
    FROM student_marks_new sm
    JOIN exam_subjects es ON es.subject_id = sm.subject_id
    WHERE sm.term_id = p_term_id
      AND sm.student_id = rec.student_id
      AND es.subject_type = 'optional';

    ------------------------------------------------------------
    -- 6. FINAL GPA
    ------------------------------------------------------------
    v_final_gpa := COALESCE(v_grade.grade_point,0);

    IF v_has_failed_compulsory THEN
        v_final_gpa := 0;
    ELSE
        v_final_gpa := v_final_gpa + v_optional_bonus;
    END IF;

    IF v_final_gpa > 5 THEN
        v_final_gpa := 5;
    END IF;

    ------------------------------------------------------------
    -- 7. UPSERT RESULT
    ------------------------------------------------------------
    INSERT INTO compiled_results (
        term_id,
        student_id,
        total_marks_obtained,
        total_full_marks,
        percentage,
        gpa,
        grade,
        is_failed
    )
    VALUES (
        p_term_id,
        rec.student_id,
        v_total_marks,
        v_total_full_marks,
        v_percentage,
        v_final_gpa,
        v_grade.grade_name,
        v_has_failed_compulsory
    )
    ON CONFLICT (term_id, student_id)
    DO UPDATE SET
        total_marks_obtained = EXCLUDED.total_marks_obtained,
        total_full_marks = EXCLUDED.total_full_marks,
        percentage = EXCLUDED.percentage,
        gpa = EXCLUDED.gpa,
        grade = EXCLUDED.grade,
        is_failed = EXCLUDED.is_failed;

    ------------------------------------------------------------
    -- 8. COUNTER
    ------------------------------------------------------------
    IF v_has_failed_compulsory THEN
        v_failed := v_failed + 1;
    ELSE
        v_passed := v_passed + 1;
    END IF;

END LOOP;

RETURN QUERY SELECT
    (v_passed + v_failed)::INT,
    v_passed,
    v_failed;

END;
$$;


ALTER FUNCTION public.generate_term_result(p_term_id uuid) OWNER TO postgres;

--
-- Name: get_academic_year_dependencies(uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_academic_year_dependencies(year_id uuid) RETURNS TABLE(table_name text, column_name text, row_count bigint, delete_rule text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $_$
DECLARE
  tbl record;
  cnt bigint;
BEGIN
  FOR tbl IN
    SELECT
      tc.table_name,
      kcu.column_name,
      rc.delete_rule
    FROM information_schema.table_constraints tc
    JOIN information_schema.key_column_usage kcu
      ON tc.constraint_name = kcu.constraint_name
    JOIN information_schema.constraint_column_usage ccu
      ON tc.constraint_name = ccu.constraint_name
    JOIN information_schema.referential_constraints rc
      ON tc.constraint_name = rc.constraint_name
    WHERE tc.constraint_type = 'FOREIGN KEY'
      AND ccu.table_name = 'academic_years'
      AND ccu.column_name = 'id'
      AND tc.table_schema = 'public'
      AND rc.delete_rule IN ('NO ACTION', 'RESTRICT')
  LOOP
    EXECUTE format(
      'SELECT count(*) FROM public.%I WHERE %I = $1',
      tbl.table_name, tbl.column_name
    ) INTO cnt USING year_id;

    IF cnt > 0 THEN
      table_name := tbl.table_name;
      column_name := tbl.column_name;
      row_count := cnt;
      delete_rule := tbl.delete_rule;
      RETURN NEXT;
    END IF;
  END LOOP;
END;
$_$;


ALTER FUNCTION public.get_academic_year_dependencies(year_id uuid) OWNER TO postgres;

--
-- Name: get_all_student_due_details(uuid, uuid, uuid, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_all_student_due_details(p_academic_year_id uuid DEFAULT NULL::uuid, p_class_id uuid DEFAULT NULL::uuid, p_section_id uuid DEFAULT NULL::uuid, p_status text DEFAULT 'active'::text) RETURNS TABLE(student_id uuid, admission_no text, student_name text, class_name text, section_name text, month text, category_name text, expected_amount numeric, paid_amount numeric, due_amount numeric, fine_amount numeric, discount_amount numeric, status text, due_date date, is_advance boolean, days_overdue integer, total_due numeric, net_due numeric)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    RETURN QUERY
    WITH student_list AS (
        SELECT 
            s.id,
            s.student_id AS admission_no,
            s.name AS student_name,
            c.name AS class_name,
            sec.name AS section_name
        FROM public.students s
        LEFT JOIN public.classes c ON c.id = s.class_id
        LEFT JOIN public.sections sec ON sec.id = s.section_id
        WHERE s.status = p_status
            AND (p_class_id IS NULL OR s.class_id = p_class_id)
            AND (p_section_id IS NULL OR s.section_id = p_section_id)
    ),
    student_total AS (
        SELECT 
            sfd.student_id,
            COALESCE(SUM(sfd.due_amount), 0) AS total_due
        FROM public.student_fee_dues sfd
        WHERE (p_academic_year_id IS NULL OR sfd.academic_year_id = p_academic_year_id)
        GROUP BY sfd.student_id
    ),
    advance_total AS (
        SELECT 
            fp.student_id,
            COALESCE(SUM(pa.amount), 0) AS total_advance
        FROM public.payment_allocations pa
        JOIN public.fee_payments fp ON fp.id = pa.payment_id
        WHERE pa.allocation_type IN ('advance', 'advance_global')
        GROUP BY fp.student_id
    )
    SELECT 
        sl.id AS student_id,
        sl.admission_no::TEXT,
        sl.student_name::TEXT,
        sl.class_name::TEXT,
        sl.section_name::TEXT,
        sfd.month::TEXT,
        COALESCE(fc.name, 'N/A')::TEXT AS category_name,
        sfd.expected_amount,
        sfd.paid_amount,
        sfd.due_amount,
        sfd.fine_amount,
        sfd.discount_amount,
        sfd.status::TEXT,
        sfd.due_date,
        sfd.is_advance,
        CASE 
            WHEN sfd.due_date < CURRENT_DATE AND sfd.due_amount > 0 
            THEN (CURRENT_DATE - sfd.due_date)::INTEGER
            ELSE 0
        END AS days_overdue,
        COALESCE(st.total_due, 0) AS total_due,
        GREATEST(0, COALESCE(st.total_due, 0) - COALESCE(adv.total_advance, 0)) AS net_due
    FROM student_list sl
    JOIN public.student_fee_dues sfd ON sfd.student_id = sl.id
    LEFT JOIN public.fee_categories fc ON fc.id = sfd.category_id
    LEFT JOIN student_total st ON st.student_id = sl.id
    LEFT JOIN advance_total adv ON adv.student_id = sl.id
    WHERE (p_academic_year_id IS NULL OR sfd.academic_year_id = p_academic_year_id)
        AND sfd.due_amount > 0
    ORDER BY net_due DESC, sfd.month ASC, fc.name ASC;
END;
$$;


ALTER FUNCTION public.get_all_student_due_details(p_academic_year_id uuid, p_class_id uuid, p_section_id uuid, p_status text) OWNER TO postgres;

--
-- Name: get_all_student_fee_summary(uuid, uuid, uuid, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_all_student_fee_summary(p_academic_year_id uuid DEFAULT NULL::uuid, p_class_id uuid DEFAULT NULL::uuid, p_section_id uuid DEFAULT NULL::uuid, p_status text DEFAULT 'active'::text) RETURNS TABLE(student_id uuid, admission_no text, student_name text, class_name text, section_name text, total_expected numeric, total_paid numeric, total_due numeric, total_fine numeric, total_discount numeric, total_advance numeric, net_due numeric, paid_months integer, partial_months integer, pending_months integer, overdue_months integer, total_months integer, due_status text)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    RETURN QUERY
    WITH student_list AS (
        SELECT 
            s.id,
            s.student_id AS admission_no,
            s.name AS student_name,
            c.name AS class_name,
            sec.name AS section_name,
            s.class_id,
            s.section_id
        FROM public.students s
        LEFT JOIN public.classes c ON c.id = s.class_id
        LEFT JOIN public.sections sec ON sec.id = s.section_id
        WHERE s.status = p_status
            AND (p_class_id IS NULL OR s.class_id = p_class_id)
            AND (p_section_id IS NULL OR s.section_id = p_section_id)
    ),
    fee_summary AS (
        SELECT 
            sfd.student_id,
            COALESCE(SUM(sfd.expected_amount), 0) AS total_expected,
            COALESCE(SUM(sfd.paid_amount), 0) AS total_paid,
            COALESCE(SUM(sfd.due_amount), 0) AS total_due,
            COALESCE(SUM(sfd.fine_amount), 0) AS total_fine,
            COALESCE(SUM(sfd.discount_amount), 0) AS total_discount,
            COUNT(CASE WHEN sfd.status = 'paid' THEN 1 END) AS paid_months,
            COUNT(CASE WHEN sfd.status = 'partial' THEN 1 END) AS partial_months,
            COUNT(CASE WHEN sfd.status = 'pending' THEN 1 END) AS pending_months,
            COUNT(CASE WHEN sfd.status = 'overdue' THEN 1 END) AS overdue_months,
            COUNT(*) AS total_months
        FROM public.student_fee_dues sfd
        WHERE (p_academic_year_id IS NULL OR sfd.academic_year_id = p_academic_year_id)
        GROUP BY sfd.student_id
    ),
    advance_summary AS (
        SELECT 
            fp.student_id,
            COALESCE(SUM(pa.amount), 0) AS total_advance
        FROM public.payment_allocations pa
        JOIN public.fee_payments fp ON fp.id = pa.payment_id
        WHERE pa.allocation_type IN ('advance', 'advance_global')
        GROUP BY fp.student_id
    )
    SELECT 
        sl.id AS student_id,
        sl.admission_no,
        sl.student_name,
        sl.class_name,
        sl.section_name,
        COALESCE(fs.total_expected, 0) AS total_expected,
        COALESCE(fs.total_paid, 0) AS total_paid,
        COALESCE(fs.total_due, 0) AS total_due,
        COALESCE(fs.total_fine, 0) AS total_fine,
        COALESCE(fs.total_discount, 0) AS total_discount,
        COALESCE(adv.total_advance, 0) AS total_advance,
        GREATEST(0, COALESCE(fs.total_due, 0) - COALESCE(adv.total_advance, 0)) AS net_due,
        COALESCE(fs.paid_months, 0) AS paid_months,
        COALESCE(fs.partial_months, 0) AS partial_months,
        COALESCE(fs.pending_months, 0) AS pending_months,
        COALESCE(fs.overdue_months, 0) AS overdue_months,
        COALESCE(fs.total_months, 0) AS total_months,
        CASE 
            WHEN COALESCE(fs.total_due, 0) <= 0 THEN '✅ Paid'
            WHEN COALESCE(fs.overdue_months, 0) > 0 THEN '⚠️ Overdue'
            WHEN COALESCE(fs.partial_months, 0) > 0 THEN '🟡 Partial'
            ELSE '🔴 Pending'
        END AS due_status
    FROM student_list sl
    LEFT JOIN fee_summary fs ON fs.student_id = sl.id
    LEFT JOIN advance_summary adv ON adv.student_id = sl.id
    ORDER BY net_due DESC;
END;
$$;


ALTER FUNCTION public.get_all_student_fee_summary(p_academic_year_id uuid, p_class_id uuid, p_section_id uuid, p_status text) OWNER TO postgres;

--
-- Name: get_class_highest_marks(uuid, uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_class_highest_marks(p_class_id uuid, p_exam_id uuid) RETURNS TABLE(subject_id uuid, max_marks numeric)
    LANGUAGE plpgsql
    AS $$
BEGIN
    RETURN QUERY
    SELECT sm.subject_id, MAX(sm.ct_marks + sm.exam_marks)::NUMERIC
    FROM student_marks sm
    JOIN students s ON sm.student_id = s.id
    WHERE s.class_id = p_class_id AND sm.exam_type_id = p_exam_id
    GROUP BY sm.subject_id;
END;
$$;


ALTER FUNCTION public.get_class_highest_marks(p_class_id uuid, p_exam_id uuid) OWNER TO postgres;

--
-- Name: get_current_academic_year(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_current_academic_year() RETURNS TABLE(id uuid, name character varying, year_name character varying)
    LANGUAGE sql STABLE
    AS $$
  SELECT id, name, year_name 
  FROM public.academic_years 
  WHERE is_current = true 
  LIMIT 1;
$$;


ALTER FUNCTION public.get_current_academic_year() OWNER TO postgres;

--
-- Name: get_current_uid(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_current_uid() RETURNS uuid
    LANGUAGE sql STABLE
    AS $$
  SELECT auth.uid();
$$;


ALTER FUNCTION public.get_current_uid() OWNER TO postgres;

--
-- Name: get_daily_payments(date); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_daily_payments(p_date date) RETURNS TABLE(id uuid, receipt_no character varying, student_id uuid, student_name character varying, admission_no character varying, roll_no character varying, class_name character varying, section_name character varying, father_name character varying, phone character varying, amount numeric, payment_method character varying, transaction_id character varying, payment_date timestamp with time zone, created_at timestamp with time zone, collected_by character varying, note text)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
  RETURN QUERY
  SELECT 
    fp.id,
    fp.receipt_no,
    fp.student_id,
    COALESCE(s.name, 'Unknown') AS student_name,
    COALESCE(s.admission_no, '') AS admission_no,
    COALESCE(s.roll_no, '') AS roll_no,
    COALESCE(c.name, 'N/A') AS class_name,
    COALESCE(sec.name, 'N/A') AS section_name,
    COALESCE(s.father_name, s.fathers_contact, '') AS father_name,
    COALESCE(s.fathers_contact, s.mothers_contact, '') AS phone,
    fp.amount,
    fp.payment_method,
    fp.transaction_id,
    fp.payment_date,
    fp.created_at,
    fp.collected_by,
    fp.note
  FROM fee_payments fp
  LEFT JOIN students s ON s.id = fp.student_id
  LEFT JOIN classes c ON c.id = s.class_id
  LEFT JOIN sections sec ON sec.id = s.section_id
  WHERE DATE(fp.created_at) = p_date OR DATE(fp.payment_date) = p_date
  ORDER BY fp.created_at DESC;
END;
$$;


ALTER FUNCTION public.get_daily_payments(p_date date) OWNER TO postgres;

--
-- Name: get_due_filter_options(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_due_filter_options() RETURNS TABLE(classes json, sections json, due_ranges json)
    LANGUAGE plpgsql STABLE
    AS $$
BEGIN
  -- Get all classes with due student counts
  RETURN QUERY
  SELECT 
    (SELECT JSON_AGG(
      JSON_BUILD_OBJECT(
        'id', c.id,
        'name', c.name,
        'due_count', COUNT(DISTINCT s.id)
      )
     ) FROM classes c
     LEFT JOIN students s ON s.class_id = c.id
     LEFT JOIN fee_transactions ft ON ft.student_id = s.id AND ft.due_amount > 0
     GROUP BY c.id) AS classes,
     
    (SELECT JSON_AGG(
      JSON_BUILD_OBJECT(
        'id', sec.id,
        'name', sec.name,
        'class_id', sec.class_id
      )
     ) FROM sections sec) AS sections,
     
    (SELECT JSON_AGG(
      JSON_BUILD_OBJECT(
        'label', range_label,
        'min', min_val,
        'max', max_val
      )
     ) FROM (VALUES 
      ('Below 1000', 0, 1000),
      ('1000 - 5000', 1000, 5000),
      ('5000 - 10000', 5000, 10000),
      ('Above 10000', 10000, NULL)
     ) AS ranges(range_label, min_val, max_val)) AS due_ranges;
END;
$$;


ALTER FUNCTION public.get_due_filter_options() OWNER TO postgres;

--
-- Name: get_due_students(uuid, uuid, text, numeric, numeric, text, integer, integer); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_due_students(p_class_id uuid DEFAULT NULL::uuid, p_section_id uuid DEFAULT NULL::uuid, p_search text DEFAULT NULL::text, p_min_due numeric DEFAULT NULL::numeric, p_max_due numeric DEFAULT NULL::numeric, p_status text DEFAULT NULL::text, p_limit integer DEFAULT 1000, p_offset integer DEFAULT 0) RETURNS TABLE(student_id uuid, student_name text, admission_no text, roll_no text, class_id uuid, class_name text, section_id uuid, section_name text, father_name text, mother_name text, phone text, email text, total_fees numeric, total_paid numeric, due_amount numeric, last_payment_date timestamp with time zone, days_overdue integer, overdue_status text, student_status text, created_at timestamp with time zone)
    LANGUAGE plpgsql STABLE
    AS $$
BEGIN
  RETURN QUERY
  WITH 
  -- 1. Get all fee transactions per student
  fee_summary AS (
    SELECT 
      ft.student_id,
      SUM(ft.amount) AS total_fees,
      SUM(ft.paid_amount) AS total_paid,
      SUM(ft.due_amount) AS due_amount,
      STRING_AGG(DISTINCT ft.status, ',') AS statuses,
      MIN(ft.due_date) AS earliest_due_date
    FROM fee_transactions ft
    WHERE ft.status != 'cancelled'
    GROUP BY ft.student_id
    HAVING SUM(ft.due_amount) > 0
  ),
  
  -- 2. Get last payment date
  last_payment AS (
    SELECT DISTINCT ON (fp.student_id)
      fp.student_id,
      fp.payment_date AS last_payment_date
    FROM fee_payments fp
    ORDER BY fp.student_id, fp.payment_date DESC
  ),
  
  -- 3. Main query with all joins
  due_students AS (
    SELECT 
      -- Student Info
      s.id AS student_id,
      s.name AS student_name,
      s.admission_no,
      s.roll_no,
      
      -- Class & Section
      c.id AS class_id,
      c.name AS class_name,
      sec.id AS section_id,
      sec.name AS section_name,
      
      -- Contact Info
      s.father_name,
      s.mother_name,
      COALESCE(s.fathers_contact, s.mothers_contact, s.contact) AS phone,
      s.email,
      
      -- Fee Summary
      COALESCE(fs.total_fees, 0) AS total_fees,
      COALESCE(fs.total_paid, 0) AS total_paid,
      COALESCE(fs.due_amount, 0) AS due_amount,
      
      -- Payment Tracking
      lp.last_payment_date,
      
      -- Days overdue calculation
      CASE 
        WHEN fs.earliest_due_date IS NULL THEN 0
        WHEN fs.earliest_due_date < CURRENT_DATE 
        THEN EXTRACT(DAY FROM (CURRENT_DATE - fs.earliest_due_date))
        ELSE 0
      END AS days_overdue,
      
      -- Status
      s.status AS student_status,
      s.created_at
      
    FROM students s
    LEFT JOIN classes c ON c.id = s.class_id
    LEFT JOIN sections sec ON sec.id = s.section_id
    LEFT JOIN fee_summary fs ON fs.student_id = s.id
    LEFT JOIN last_payment lp ON lp.student_id = s.id
    
    WHERE s.status = 'active'
      AND COALESCE(fs.due_amount, 0) > 0
  )
  
  -- Apply filters
  SELECT 
    ds.student_id,
    ds.student_name,
    ds.admission_no,
    ds.roll_no,
    ds.class_id,
    ds.class_name,
    ds.section_id,
    ds.section_name,
    ds.father_name,
    ds.mother_name,
    ds.phone,
    ds.email,
    ds.total_fees,
    ds.total_paid,
    ds.due_amount,
    ds.last_payment_date,
    ds.days_overdue,
    CASE 
      WHEN ds.days_overdue > 30 THEN 'Critical'
      WHEN ds.days_overdue > 15 THEN 'High'
      WHEN ds.days_overdue > 7 THEN 'Medium'
      WHEN ds.days_overdue > 0 THEN 'Low'
      ELSE 'Current'
    END AS overdue_status,
    ds.student_status,
    ds.created_at
  FROM due_students ds
  WHERE 
    (p_class_id IS NULL OR ds.class_id = p_class_id)
    AND (p_section_id IS NULL OR ds.section_id = p_section_id)
    AND (p_search IS NULL OR (
      ds.student_name ILIKE '%' || p_search || '%' OR
      ds.admission_no ILIKE '%' || p_search || '%' OR
      ds.roll_no ILIKE '%' || p_search || '%' OR
      ds.father_name ILIKE '%' || p_search || '%' OR
      ds.phone ILIKE '%' || p_search || '%'
    ))
    AND (p_min_due IS NULL OR ds.due_amount >= p_min_due)
    AND (p_max_due IS NULL OR ds.due_amount <= p_max_due)
    AND (p_status IS NULL OR ds.overdue_status = p_status)
  ORDER BY ds.due_amount DESC
  LIMIT p_limit
  OFFSET p_offset;
END;
$$;


ALTER FUNCTION public.get_due_students(p_class_id uuid, p_section_id uuid, p_search text, p_min_due numeric, p_max_due numeric, p_status text, p_limit integer, p_offset integer) OWNER TO postgres;

--
-- Name: get_due_students_summary(uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_due_students_summary(p_academic_year_id uuid DEFAULT NULL::uuid) RETURNS TABLE(id uuid, name character varying, admission_no character varying, class_name character varying, section_name character varying, total_due numeric)
    LANGUAGE sql
    AS $$
  SELECT 
    s.id,
    s.name,
    s.admission_no,
    c.name AS class_name,
    sec.name AS section_name,
    COALESCE(SUM(fi.due_amount), 0) AS total_due
  FROM students s
  LEFT JOIN classes c ON c.id = s.class_id
  LEFT JOIN sections sec ON sec.id = s.section_id
  LEFT JOIN fee_invoices fi ON fi.student_id = s.id
    AND (p_academic_year_id IS NULL OR fi.academic_year_id = p_academic_year_id)
  WHERE s.status = 'active'
  GROUP BY s.id, s.name, s.admission_no, c.name, sec.name
  HAVING COALESCE(SUM(fi.due_amount), 0) > 0
  ORDER BY total_due DESC;
$$;


ALTER FUNCTION public.get_due_students_summary(p_academic_year_id uuid) OWNER TO postgres;

--
-- Name: get_generation_summary(uuid, uuid, uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_generation_summary(p_term_id uuid, p_class_id uuid, p_section_id uuid) RETURNS TABLE(term_name character varying, class_name character varying, section_name character varying, total_students bigint, total_subjects bigint, locked_subjects_count bigint, is_generated boolean, subjects jsonb)
    LANGUAGE plpgsql STABLE
    AS $$
DECLARE
    v_total_students BIGINT;
BEGIN
    -- Get total students
    SELECT COUNT(*) INTO v_total_students
    FROM public.students
    WHERE class_id = p_class_id 
        AND section_id = p_section_id
        AND status = 'active';
    
    RETURN QUERY
    SELECT 
        et.name,
        c.name,
        sec.name,
        v_total_students,
        COUNT(DISTINCT es.id)::BIGINT,
        COUNT(DISTINCT CASE 
            WHEN (
                SELECT COUNT(*) 
                FROM public.student_marks_new smn
                WHERE smn.exam_subject_id = es.id
                    AND smn.entry_status = 'locked'
                    AND smn.term_id = p_term_id
            ) = v_total_students 
            THEN es.id 
        END)::BIGINT,
        EXISTS(SELECT 1 FROM public.compiled_results WHERE term_id = p_term_id LIMIT 1),
        COALESCE(
            (SELECT JSONB_AGG(
                JSONB_BUILD_OBJECT(
                    'exam_subject_id', es.id,
                    'subject_name', s.name,
                    'full_marks', es.full_marks,
                    'pass_marks', es.pass_marks,
                    'total_students', v_total_students,
                    'locked_count', COALESCE(lock_stats.locked_count, 0),
                    'is_fully_locked', COALESCE(lock_stats.locked_count = v_total_students AND v_total_students > 0, FALSE)
                ) ORDER BY s.name
            )
            FROM public.exam_subjects es
            JOIN public.subjects s ON s.id = es.subject_id
            LEFT JOIN LATERAL (
                SELECT COUNT(DISTINCT smn.student_id) as locked_count
                FROM public.student_marks_new smn
                WHERE smn.exam_subject_id = es.id
                    AND smn.entry_status = 'locked'
                    AND smn.term_id = p_term_id
            ) lock_stats ON TRUE
            WHERE es.term_id = p_term_id AND es.class_id = p_class_id),
            '[]'::JSONB
        ) as subjects
    FROM public.exam_terms et
    CROSS JOIN public.classes c
    CROSS JOIN public.sections sec
    LEFT JOIN public.exam_subjects es ON es.term_id = p_term_id AND es.class_id = p_class_id
    LEFT JOIN public.subjects s ON s.id = es.subject_id
    WHERE et.id = p_term_id
        AND c.id = p_class_id
        AND sec.id = p_section_id
    GROUP BY et.name, c.name, sec.name;
END;
$$;


ALTER FUNCTION public.get_generation_summary(p_term_id uuid, p_class_id uuid, p_section_id uuid) OWNER TO postgres;

--
-- Name: get_gpa_from_percentage(numeric); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_gpa_from_percentage(p_percentage numeric) RETURNS numeric
    LANGUAGE plpgsql STABLE
    AS $$
DECLARE
    v_gpa NUMERIC;
BEGIN
    SELECT grade_point INTO v_gpa
    FROM public.grading_rules
    WHERE p_percentage BETWEEN min_mark AND max_mark
    ORDER BY academic_year_id NULLS LAST
    LIMIT 1;
    
    RETURN COALESCE(v_gpa, 0.00);
END;
$$;


ALTER FUNCTION public.get_gpa_from_percentage(p_percentage numeric) OWNER TO postgres;

--
-- Name: get_grade_from_gpa(numeric); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_grade_from_gpa(p_gpa numeric) RETURNS TABLE(grade_name character varying, grade_point numeric, remarks character varying)
    LANGUAGE plpgsql STABLE
    AS $$
BEGIN
    RETURN QUERY
    SELECT 
        gs.grade_name::VARCHAR,
        gs.grade_point::NUMERIC,
        gs.remarks::VARCHAR
    FROM public.grading_system gs
    WHERE p_gpa BETWEEN gs.grade_point - 0.01 AND gs.grade_point + 0.99
    ORDER BY gs.grade_point DESC
    LIMIT 1;
    
    IF NOT FOUND THEN
        RETURN QUERY
        SELECT 
            CASE 
                WHEN p_gpa >= 5.00 THEN 'A+'::VARCHAR
                WHEN p_gpa >= 4.00 THEN 'A'::VARCHAR
                WHEN p_gpa >= 3.50 THEN 'A-'::VARCHAR
                WHEN p_gpa >= 3.00 THEN 'B'::VARCHAR
                WHEN p_gpa >= 2.00 THEN 'C'::VARCHAR
                WHEN p_gpa >= 1.00 THEN 'D'::VARCHAR
                ELSE 'F'::VARCHAR
            END AS grade_name,
            FLOOR(p_gpa * 2) / 2 AS grade_point,
            CASE 
                WHEN p_gpa >= 5.00 THEN 'Excellent'::VARCHAR
                WHEN p_gpa >= 4.00 THEN 'Very Good'::VARCHAR
                WHEN p_gpa >= 3.50 THEN 'Good'::VARCHAR
                WHEN p_gpa >= 3.00 THEN 'Satisfactory'::VARCHAR
                WHEN p_gpa >= 2.00 THEN 'Average'::VARCHAR
                WHEN p_gpa >= 1.00 THEN 'Pass'::VARCHAR
                ELSE 'Fail'::VARCHAR
            END AS remarks;
    END IF;
END;
$$;


ALTER FUNCTION public.get_grade_from_gpa(p_gpa numeric) OWNER TO postgres;

--
-- Name: get_grade_from_percentage(numeric); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_grade_from_percentage(p_percentage numeric) RETURNS character varying
    LANGUAGE plpgsql STABLE
    AS $$
DECLARE
    v_grade VARCHAR;
BEGIN
    SELECT grade_name INTO v_grade
    FROM public.grading_rules
    WHERE p_percentage BETWEEN min_mark AND max_mark
    ORDER BY academic_year_id NULLS LAST
    LIMIT 1;
    
    RETURN COALESCE(v_grade, 'F');
END;
$$;


ALTER FUNCTION public.get_grade_from_percentage(p_percentage numeric) OWNER TO postgres;

--
-- Name: get_grade_from_percentage(numeric, uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_grade_from_percentage(p_percentage numeric, p_academic_year_id uuid) RETURNS TABLE(grade_name character varying, grade_point numeric)
    LANGUAGE plpgsql STABLE
    AS $$
BEGIN
    RETURN QUERY
    SELECT gr.grade_name, gr.grade_point
    FROM public.grading_rules gr
    WHERE (gr.academic_year_id = p_academic_year_id OR gr.academic_year_id IS NULL)
        AND p_percentage BETWEEN gr.min_mark AND gr.max_mark
    ORDER BY gr.academic_year_id NULLS LAST
    LIMIT 1;
    
    -- Fallback if no grade found
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'F'::VARCHAR(5), 0.00::NUMERIC(3,2);
    END IF;
END;
$$;


ALTER FUNCTION public.get_grade_from_percentage(p_percentage numeric, p_academic_year_id uuid) OWNER TO postgres;

--
-- Name: get_month_range(uuid, uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_month_range(p_category_id uuid, p_payment_id uuid) RETURNS text
    LANGUAGE plpgsql
    AS $$
DECLARE
  v_months TEXT[];
  v_frequency TEXT;
  v_custom_months JSONB;
  v_month_count INTEGER;
  v_month_text TEXT;
  v_result TEXT;
  v_year TEXT;
  v_month_num INTEGER;
  v_month_name TEXT;
  v_clean_month TEXT;
BEGIN
  -- ক্যাটাগরির ফ্রিকোয়েন্সি বের করুন
  SELECT frequency, custom_schedule INTO v_frequency, v_custom_months
  FROM fee_categories
  WHERE id = p_category_id;
  
  -- monthly ফি জন্য মাসের তালিকা তৈরি করুন
  IF v_frequency = 'monthly' THEN
    SELECT ARRAY_AGG(month ORDER BY month) INTO v_months
    FROM payment_allocations
    WHERE payment_id = p_payment_id AND category_id = p_category_id
    AND month IS NOT NULL AND month != 'null';
    
    v_month_count := array_length(v_months, 1);
    
    IF v_month_count = 1 THEN
      -- এক মাস
      v_year := SPLIT_PART(v_months[1], '-', 1);
      v_month_num := SPLIT_PART(v_months[1], '-', 2)::INTEGER;
      RETURN TO_CHAR(
        (v_year || '-' || LPAD(v_month_num::TEXT, 2, '0') || '-01')::DATE, 
        'Month YYYY'
      );
    ELSIF v_month_count > 1 THEN
      -- একাধিক মাস
      v_result := '';
      v_year := SPLIT_PART(v_months[1], '-', 1);
      
      FOR i IN 1..v_month_count LOOP
        v_clean_month := REPLACE(REPLACE(REPLACE(v_months[i], '(', ''), ')', ''), ' ', '');
        v_month_num := SPLIT_PART(v_clean_month, '-', 2)::INTEGER;
        v_month_name := TO_CHAR(
          (v_year || '-' || LPAD(v_month_num::TEXT, 2, '0') || '-01')::DATE, 
          'Month'
        );
        v_month_name := TRIM(v_month_name);
        
        IF i > 1 THEN
          v_result := v_result || ', ';
        END IF;
        v_result := v_result || v_month_name;
      END LOOP;
      
      RETURN v_result || ' ' || v_year;
    END IF;
  END IF;
  
  -- custom ফ্রিকোয়েন্সির জন্য
  IF v_frequency = 'custom' AND v_custom_months IS NOT NULL THEN
    -- payment_allocations থেকে আসল ডেটা নিন
    SELECT ARRAY_AGG(month ORDER BY month) INTO v_months
    FROM payment_allocations
    WHERE payment_id = p_payment_id AND category_id = p_category_id
    AND month IS NOT NULL AND month != 'null';
    
    IF v_months IS NOT NULL AND array_length(v_months, 1) > 0 THEN
      v_month_count := array_length(v_months, 1);
      v_result := '';
      v_year := SPLIT_PART(v_months[1], '-', 1);
      
      FOR i IN 1..v_month_count LOOP
        v_clean_month := REPLACE(REPLACE(REPLACE(v_months[i], '(', ''), ')', ''), ' ', '');
        v_month_num := SPLIT_PART(v_clean_month, '-', 2)::INTEGER;
        v_month_name := TO_CHAR(
          (v_year || '-' || LPAD(v_month_num::TEXT, 2, '0') || '-01')::DATE, 
          'Month'
        );
        v_month_name := TRIM(v_month_name);
        
        IF i > 1 THEN
          v_result := v_result || ', ';
        END IF;
        v_result := v_result || v_month_name;
      END LOOP;
      
      RETURN v_result || ' ' || v_year;
    ELSE
      -- custom_schedule থেকে ডেটা ব্যবহার করুন
      SELECT ARRAY_AGG(m::TEXT ORDER BY m::INTEGER) INTO v_months
      FROM jsonb_array_elements_text(v_custom_months->'months') m;
      
      IF v_months IS NOT NULL AND array_length(v_months, 1) > 0 THEN
        v_result := '';
        v_year := EXTRACT(YEAR FROM CURRENT_DATE)::TEXT;
        
        FOR i IN 1..array_length(v_months, 1) LOOP
          v_month_num := v_months[i]::INTEGER;
          v_month_name := TO_CHAR(
            (v_year || '-' || LPAD(v_month_num::TEXT, 2, '0') || '-01')::DATE, 
            'Month'
          );
          v_month_name := TRIM(v_month_name);
          
          IF i > 1 THEN
            v_result := v_result || ', ';
          END IF;
          v_result := v_result || v_month_name;
        END LOOP;
        
        RETURN v_result || ' ' || v_year;
      END IF;
    END IF;
  END IF;
  
  -- ডিফল্ট: একক মাস দেখান
  SELECT month INTO v_month_text
  FROM payment_allocations
  WHERE payment_id = p_payment_id AND category_id = p_category_id
  AND month IS NOT NULL AND month != 'null'
  LIMIT 1;
  
  IF v_month_text IS NOT NULL THEN
    v_clean_month := REPLACE(REPLACE(REPLACE(v_month_text, '(', ''), ')', ''), ' ', '');
    v_year := SPLIT_PART(v_clean_month, '-', 1);
    v_month_num := SPLIT_PART(v_clean_month, '-', 2)::INTEGER;
    RETURN TO_CHAR(
      (v_year || '-' || LPAD(v_month_num::TEXT, 2, '0') || '-01')::DATE, 
      'Month YYYY'
    );
  END IF;
  
  RETURN '—';
END;
$$;


ALTER FUNCTION public.get_month_range(p_category_id uuid, p_payment_id uuid) OWNER TO postgres;

--
-- Name: get_monthly_payroll_report(integer, integer); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_monthly_payroll_report(p_month integer, p_year integer) RETURNS TABLE(total_staff integer, total_payroll_payable numeric, total_paid_amount numeric, total_due_amount numeric)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    RETURN QUERY
    SELECT 
        COUNT(DISTINCT sb.staff_id)::INT AS total_staff,
        COALESCE(SUM(sb.expected_salary), 0) AS total_payroll_payable,  -- ✅ FIXED
        COALESCE(SUM(sb.paid_amount), 0) AS total_paid_amount,
        COALESCE(SUM(sb.due_amount), 0) AS total_due_amount
    FROM public.salary_balances sb
    WHERE sb.month = (
      CASE p_month
        WHEN 1  THEN 'January'   WHEN 2  THEN 'February'
        WHEN 3  THEN 'March'     WHEN 4  THEN 'April'
        WHEN 5  THEN 'May'       WHEN 6  THEN 'June'
        WHEN 7  THEN 'July'      WHEN 8  THEN 'August'
        WHEN 9  THEN 'September' WHEN 10 THEN 'October'
        WHEN 11 THEN 'November'  WHEN 12 THEN 'December'
        ELSE p_month::text
      END
    )
    AND sb.year = p_year;
END;
$$;


ALTER FUNCTION public.get_monthly_payroll_report(p_month integer, p_year integer) OWNER TO postgres;

--
-- Name: get_staff_payslip_data(uuid, integer, integer); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_staff_payslip_data(p_staff_id uuid, p_month integer, p_year integer) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
  v_result JSONB;
  v_month_str text;
BEGIN
  v_month_str := CASE p_month
    WHEN 1  THEN 'January'   WHEN 2  THEN 'February'
    WHEN 3  THEN 'March'     WHEN 4  THEN 'April'
    WHEN 5  THEN 'May'       WHEN 6  THEN 'June'
    WHEN 7  THEN 'July'      WHEN 8  THEN 'August'
    WHEN 9  THEN 'September' WHEN 10 THEN 'October'
    WHEN 11 THEN 'November'  WHEN 12 THEN 'December'
    ELSE p_month::text
  END;

  SELECT jsonb_build_object(
    'staff_id', st.id,
    'staff_name', st.name,
    'designation', st.designation,
    'joining_date', st.joining_date,
    'resign_date', st.resign_date,
    'month', p_month,
    'year', p_year,
    'basic_salary', COALESCE(calc.basic_salary, 0),
    'house_rent', COALESCE(calc.house_rent, 0),
    'medical_allowance', COALESCE(calc.medical_allowance, 0),
    'conveyance', COALESCE(calc.conveyance, 0),
    'total_allowance', COALESCE(calc.total_allowance, 0),
    'total_deduction', COALESCE(calc.total_deduction, 0),
    -- ✅ FIX: use expected_salary as fallback instead of balance
    'net_salary', COALESCE(sb.expected_salary, calc.net_salary, 0),
    'paid_amount', COALESCE(sb.paid_amount, 0),
    'due_amount', COALESCE(sb.due_amount, calc.net_salary, 0),
    'status', COALESCE(sb.status, 'unpaid'),
    'due_date', sb.due_date,
    'is_pro_rata', COALESCE(calc.is_pro_rata, false),
    'days_worked', COALESCE(calc.days_worked, 0),
    'days_in_month', COALESCE(calc.days_in_month, 30),
    'is_blocked', COALESCE(calc.is_blocked, false),
    'block_reason', calc.block_reason
  ) INTO v_result
  FROM public.staff st
  LEFT JOIN public.calculate_staff_salary(st.id, p_month, p_year) calc ON true
  LEFT JOIN public.salary_balances sb 
         ON sb.staff_id = st.id 
         AND sb.month = v_month_str
         AND sb.year = p_year
  WHERE st.id = p_staff_id;

  RETURN v_result;
END;
$$;


ALTER FUNCTION public.get_staff_payslip_data(p_staff_id uuid, p_month integer, p_year integer) OWNER TO postgres;

--
-- Name: get_student_due_details(uuid, uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_student_due_details(p_student_id uuid, p_academic_year_id uuid DEFAULT NULL::uuid) RETURNS TABLE(month text, category_name text, expected_amount numeric, paid_amount numeric, due_amount numeric, fine_amount numeric, discount_amount numeric, status text, due_date date, is_advance boolean, days_overdue integer)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    RETURN QUERY
    SELECT 
        sfd.month::TEXT,
        COALESCE(fc.name, 'N/A')::TEXT AS category_name,
        sfd.expected_amount,
        sfd.paid_amount,
        sfd.due_amount,
        sfd.fine_amount,
        sfd.discount_amount,
        sfd.status::TEXT,
        sfd.due_date,
        sfd.is_advance,
        CASE 
            WHEN sfd.due_date < CURRENT_DATE AND sfd.due_amount > 0 
            THEN (CURRENT_DATE - sfd.due_date)::INTEGER
            ELSE 0
        END AS days_overdue
    FROM public.student_fee_dues sfd
    LEFT JOIN public.fee_categories fc ON fc.id = sfd.category_id
    WHERE sfd.student_id = p_student_id
        AND (p_academic_year_id IS NULL OR sfd.academic_year_id = p_academic_year_id)
        AND sfd.due_amount > 0
    ORDER BY sfd.month ASC, fc.name ASC;
END;
$$;


ALTER FUNCTION public.get_student_due_details(p_student_id uuid, p_academic_year_id uuid) OWNER TO postgres;

--
-- Name: get_student_fee_summary(uuid, uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_student_fee_summary(p_student_id uuid, p_academic_year_id uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_result jsonb;
    v_categories jsonb := '[]'::jsonb;
    v_category_map jsonb := '{}'::jsonb;
    v_total_expected numeric := 0;
    v_total_paid numeric := 0;
    v_total_due numeric := 0;
    v_total_fine numeric := 0;
    v_total_discount numeric := 0;
    v_total_advance numeric := 0;
    v_records RECORD;
    v_existing jsonb;
    v_months jsonb;
BEGIN
    -- ─────────────────────────────────────────
    -- 1. Loop through student_fee_dues
    -- ─────────────────────────────────────────
    FOR v_records IN
        SELECT 
            sfd.category_id,
            COALESCE(fc.name, 'Unknown') AS category_name,
            sfd.month,
            sfd.expected_amount,
            sfd.paid_amount,
            sfd.due_amount,
            sfd.fine_amount,
            sfd.discount_amount,
            sfd.status,
            sfd.due_date,
            sfd.is_advance
        FROM public.student_fee_dues sfd
        LEFT JOIN public.fee_categories fc ON fc.id = sfd.category_id
        WHERE sfd.student_id = p_student_id
          AND (p_academic_year_id IS NULL OR sfd.academic_year_id = p_academic_year_id)
        ORDER BY sfd.month ASC
    LOOP
        v_total_expected := v_total_expected + COALESCE(v_records.expected_amount, 0);
        v_total_paid := v_total_paid + COALESCE(v_records.paid_amount, 0);
        v_total_due := v_total_due + COALESCE(v_records.due_amount, 0);
        v_total_fine := v_total_fine + COALESCE(v_records.fine_amount, 0);
        v_total_discount := v_total_discount + COALESCE(v_records.discount_amount, 0);

        IF v_records.category_id IS NOT NULL THEN
            IF NOT v_category_map ? (v_records.category_id::text) THEN
                -- নতুন category entry
                v_category_map := v_category_map || jsonb_build_object(
                    v_records.category_id::text,
                    jsonb_build_object(
                        'category_id', v_records.category_id,
                        'category_name', v_records.category_name,
                        'total_expected', COALESCE(v_records.expected_amount, 0),
                        'total_paid', COALESCE(v_records.paid_amount, 0),
                        'total_due', COALESCE(v_records.due_amount, 0),
                        'total_fine', COALESCE(v_records.fine_amount, 0),
                        'total_discount', COALESCE(v_records.discount_amount, 0),
                        'months', jsonb_build_array(
                            jsonb_build_object(
                                'month', v_records.month,
                                'expected', COALESCE(v_records.expected_amount, 0),
                                'paid', COALESCE(v_records.paid_amount, 0),
                                'due', COALESCE(v_records.due_amount, 0),
                                'fine', COALESCE(v_records.fine_amount, 0),
                                'discount', COALESCE(v_records.discount_amount, 0),
                                'status', v_records.status,
                                'due_date', v_records.due_date,
                                'is_advance', v_records.is_advance
                            )
                        )
                    )
                );
            ELSE
                -- Existing category — aggregate
                v_existing := v_category_map -> (v_records.category_id::text);
                v_existing := jsonb_set(v_existing, '{total_expected}',
                    to_jsonb(((v_existing->>'total_expected')::numeric + COALESCE(v_records.expected_amount, 0))));
                v_existing := jsonb_set(v_existing, '{total_paid}',
                    to_jsonb(((v_existing->>'total_paid')::numeric + COALESCE(v_records.paid_amount, 0))));
                v_existing := jsonb_set(v_existing, '{total_due}',
                    to_jsonb(((v_existing->>'total_due')::numeric + COALESCE(v_records.due_amount, 0))));
                v_existing := jsonb_set(v_existing, '{total_fine}',
                    to_jsonb(((v_existing->>'total_fine')::numeric + COALESCE(v_records.fine_amount, 0))));
                v_existing := jsonb_set(v_existing, '{total_discount}',
                    to_jsonb(((v_existing->>'total_discount')::numeric + COALESCE(v_records.discount_amount, 0))));
                
                v_months := v_existing->'months';
                v_months := v_months || jsonb_build_object(
                    'month', v_records.month,
                    'expected', COALESCE(v_records.expected_amount, 0),
                    'paid', COALESCE(v_records.paid_amount, 0),
                    'due', COALESCE(v_records.due_amount, 0),
                    'fine', COALESCE(v_records.fine_amount, 0),
                    'discount', COALESCE(v_records.discount_amount, 0),
                    'status', v_records.status,
                    'due_date', v_records.due_date,
                    'is_advance', v_records.is_advance
                );
                v_existing := jsonb_set(v_existing, '{months}', v_months);
                v_category_map := v_category_map || jsonb_build_object(v_records.category_id::text, v_existing);
            END IF;
        END IF;
    END LOOP;

    -- ─────────────────────────────────────────
    -- 2. Build categories array
    -- ─────────────────────────────────────────
    IF v_category_map != '{}'::jsonb THEN
        SELECT jsonb_agg(value) INTO v_categories FROM jsonb_each(v_category_map);
    END IF;

    -- ─────────────────────────────────────────
    -- 3. Advance total (fee_payments-এ academic_year_id নেই!)
    --    তাই payment_allocations-এর month বা filter ছাড়াই
    -- ─────────────────────────────────────────
    SELECT COALESCE(SUM(pa.amount), 0)
    INTO v_total_advance
    FROM public.payment_allocations pa
    JOIN public.fee_payments fp ON fp.id = pa.payment_id
    WHERE fp.student_id = p_student_id
      AND pa.allocation_type = ANY (ARRAY['advance', 'advance_global'])
      AND pa.amount > 0;

    -- ─────────────────────────────────────────
    -- 4. Build final result (same structure রাখা)
    -- ─────────────────────────────────────────
    v_result := jsonb_build_object(
        'summary', jsonb_build_object(
            'total_expected', v_total_expected,
            'total_paid', v_total_paid,
            'total_due', v_total_due,
            'total_fine', v_total_fine,
            'total_discount', v_total_discount,
            'total_advance', v_total_advance,
            'net_due', GREATEST(0, v_total_due - v_total_advance)
        ),
        'category_breakdown', v_categories,
        'total_months_with_due', (
            SELECT COUNT(DISTINCT month)
            FROM public.student_fee_dues
            WHERE student_id = p_student_id
              AND (p_academic_year_id IS NULL OR academic_year_id = p_academic_year_id)
              AND due_amount > 0
        )
    );

    RETURN v_result;
END;
$$;


ALTER FUNCTION public.get_student_fee_summary(p_student_id uuid, p_academic_year_id uuid) OWNER TO postgres;

--
-- Name: get_student_rank(uuid, uuid, uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_student_rank(p_class_id uuid, p_exam_id uuid, p_student_id uuid) RETURNS TABLE(rank_string text)
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_rank INT;
BEGIN
    WITH ranked_students AS (
        SELECT student_id, 
               RANK() OVER (ORDER BY SUM(ct_marks + exam_marks) DESC) as student_rank
        FROM student_marks
        WHERE exam_type_id = p_exam_id
        GROUP BY student_id
    )
    SELECT student_rank INTO v_rank FROM ranked_students WHERE student_id = p_student_id;
    
    -- পজিশন সাফিক্স (1st, 2nd, 3rd) ফরম্যাট করা
    IF v_rank = 1 THEN rank_string := '1st';
    ELSIF v_rank = 2 THEN rank_string := '2nd';
    ELSIF v_rank = 3 THEN rank_string := '3rd';
    ELSE rank_string := v_rank || 'th';
    END IF;
    
    RETURN NEXT;
END;
$$;


ALTER FUNCTION public.get_student_rank(p_class_id uuid, p_exam_id uuid, p_student_id uuid) OWNER TO postgres;

--
-- Name: get_tabulation_sheet(uuid, uuid, uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_tabulation_sheet(p_term_id uuid, p_class_id uuid, p_section_id uuid DEFAULT NULL::uuid) RETURNS TABLE(student_id uuid, class_roll character varying, student_name character varying, father_name character varying, mother_name character varying, admission_no character varying, photo_url text, subjects jsonb, total_marks_obtained bigint, total_full_marks bigint, percentage numeric, gpa numeric, letter_grade character varying, section_rank bigint, class_rank bigint, pass_fail_status text, failed_subjects jsonb)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_academic_year_id UUID;
    v_elective_bonus_points INTEGER := 2;
BEGIN
    -- Get academic year
    SELECT academic_year_id INTO v_academic_year_id
    FROM public.exam_terms
    WHERE id = p_term_id;

    IF v_academic_year_id IS NULL THEN
        RAISE EXCEPTION 'Invalid term_id: %', p_term_id;
    END IF;

    -- Get bonus policy
    SELECT COALESCE(
        (setting_value->>'elective_bonus_points')::INTEGER,
        v_elective_bonus_points
    )
    INTO v_elective_bonus_points
    FROM public.exam_settings_new
    WHERE academic_year_id = v_academic_year_id
      AND setting_key = 'bonus_policy';

    RETURN QUERY
    WITH student_marks AS (
        SELECT
            s.id AS student_id,
            s.class_roll AS roll_no,
            s.name,
            s.father_name,
            s.mother_name,
            s.student_id AS admission_no,  -- এখানে ঠিক করা হয়েছে (admission_no এর পরিবর্তে student_id)
            s.student_photo_url AS photo_url,
            s.section_id,
            es.id AS exam_subject_id,
            es.subject_id,
            sub.name AS subject_name,
            es.subject_type,
            es.full_marks,
            es.pass_marks,
            COALESCE(sm.marks_obtained, 0) AS marks_obtained,
            COALESCE(sm.is_absent, false) AS is_absent,
            COALESCE(
                (SELECT gr.grade_point 
                 FROM public.grading_rules gr
                 WHERE (gr.academic_year_id = v_academic_year_id OR gr.academic_year_id IS NULL)
                   AND COALESCE(sm.marks_obtained, 0) BETWEEN gr.min_mark AND gr.max_mark
                 ORDER BY gr.academic_year_id NULLS LAST
                 LIMIT 1),
                0.00
            ) AS grade_point,
            COALESCE(
                (SELECT gr.grade_name 
                 FROM public.grading_rules gr
                 WHERE (gr.academic_year_id = v_academic_year_id OR gr.academic_year_id IS NULL)
                   AND COALESCE(sm.marks_obtained, 0) BETWEEN gr.min_mark AND gr.max_mark
                 ORDER BY gr.academic_year_id NULLS LAST
                 LIMIT 1),
                'F'
            ) AS grade_name,
            (NOT COALESCE(sm.is_absent, false) AND COALESCE(sm.marks_obtained, 0) >= es.pass_marks) AS is_passed,
            ROUND((COALESCE(sm.marks_obtained, 0) * 100.0 / NULLIF(es.full_marks, 0))::NUMERIC, 2) AS subject_percentage,
            (SELECT MAX(sm2.marks_obtained) 
             FROM public.student_marks_new sm2
             WHERE sm2.exam_subject_id = es.id
               AND sm2.term_id = p_term_id
               AND sm2.entry_status IN ('locked', 'verified')
               AND sm2.is_absent = false) AS highest_marks
        FROM public.students s
        CROSS JOIN public.exam_subjects es
        JOIN public.subjects sub ON sub.id = es.subject_id
        LEFT JOIN public.student_marks_new sm
            ON sm.student_id = s.id
            AND sm.exam_subject_id = es.id
            AND sm.term_id = p_term_id
            AND sm.entry_status IN ('locked', 'verified')
        WHERE s.status = 'active'
          AND s.class_id = p_class_id
          AND (p_section_id IS NULL OR s.section_id = p_section_id)
          AND es.term_id = p_term_id
          AND es.class_id = p_class_id
          AND (es.section_id IS NULL OR es.section_id = p_section_id OR p_section_id IS NULL)
    ),
    aggregated AS (
        SELECT
            sm.student_id,
            sm.roll_no,
            sm.name,
            sm.father_name,
            sm.mother_name,
            sm.admission_no,
            sm.photo_url,
            sm.section_id,
            SUM(sm.marks_obtained) AS total_marks_obtained,
            SUM(sm.full_marks) AS total_full_marks,
            ROUND((SUM(sm.marks_obtained) * 100.0 / NULLIF(SUM(sm.full_marks), 0))::NUMERIC, 2) AS percentage,
            ARRAY_AGG(
                CASE WHEN sm.subject_type = 'compulsory' 
                     AND NOT sm.is_absent 
                     AND sm.is_passed 
                THEN sm.grade_point ELSE NULL END
            ) FILTER (WHERE sm.subject_type = 'compulsory') AS compulsory_gps,
            COUNT(CASE WHEN sm.subject_type = 'compulsory' THEN 1 END) AS compulsory_count,
            ARRAY_AGG(
                CASE WHEN sm.subject_type IN ('elective', 'optional') 
                     AND NOT sm.is_absent 
                     AND sm.is_passed 
                THEN sm.grade_point ELSE NULL END
            ) FILTER (WHERE sm.subject_type IN ('elective', 'optional')) AS elective_gps,
            BOOL_OR(sm.subject_type = 'compulsory' AND (NOT sm.is_passed OR sm.is_absent)) AS has_failed,
            JSONB_AGG(
                JSONB_BUILD_OBJECT(
                    'subject_name', sm.subject_name,
                    'subject_type', sm.subject_type,
                    'full_marks', sm.full_marks,
                    'marks_obtained', sm.marks_obtained,
                    'pass_marks', sm.pass_marks,
                    'percentage', sm.subject_percentage,
                    'is_absent', sm.is_absent,
                    'is_passed', sm.is_passed,
                    'grade', sm.grade_name,
                    'grade_point', sm.grade_point,
                    'highest_marks', sm.highest_marks
                )
                ORDER BY sm.subject_name
            ) AS subjects_json,
            JSONB_AGG(
                JSONB_BUILD_OBJECT(
                    'subject_id', sm.subject_id,
                    'subject_name', sm.subject_name,
                    'subject_type', sm.subject_type,
                    'marks_obtained', sm.marks_obtained,
                    'pass_marks', sm.pass_marks,
                    'percentage', sm.subject_percentage,
                    'is_absent', sm.is_absent,
                    'grade', sm.grade_name
                )
            ) FILTER (WHERE NOT sm.is_passed OR sm.is_absent) AS failed_subjects_json
        FROM student_marks sm
        GROUP BY sm.student_id, sm.roll_no, sm.name, sm.father_name, 
                 sm.mother_name, sm.admission_no, sm.photo_url, sm.section_id
    ),
    gpa_calc AS (
        SELECT
            a.*,
            COALESCE(
                ROUND(
                    (SELECT COALESCE(SUM(gp), 0) FROM unnest(a.compulsory_gps) AS gp WHERE gp IS NOT NULL)::NUMERIC 
                    / NULLIF(a.compulsory_count, 0),
                    2
                ),
                0
            ) AS compulsory_gpa,
            COALESCE(
                (SELECT COALESCE(SUM(GREATEST(0, gp - v_elective_bonus_points)), 0) 
                 FROM unnest(a.elective_gps) AS gp 
                 WHERE gp IS NOT NULL),
                0
            ) AS elective_bonus
        FROM aggregated a
    ),
    final_calc AS (
        SELECT
            gc.*,
            CASE
                WHEN gc.has_failed OR gc.compulsory_count = 0 THEN 0.00
                ELSE LEAST(
                    ROUND(
                        (gc.compulsory_gpa * gc.compulsory_count + gc.elective_bonus) 
                        / gc.compulsory_count,
                        2
                    ),
                    5.00
                )
            END AS final_gpa,
            CASE
                WHEN gc.has_failed THEN 'Failed'
                ELSE 'Passed'
            END AS pass_fail_status
        FROM gpa_calc gc
    ),
    with_grade AS (
        SELECT
            fc.*,
            COALESCE(
                (SELECT grade_name FROM public.get_grade_from_gpa(fc.final_gpa) LIMIT 1),
                'F'
            ) AS letter_grade
        FROM final_calc fc
    ),
    ranked AS (
        SELECT
            wg.student_id,
            ROW_NUMBER() OVER (ORDER BY wg.final_gpa DESC, wg.total_marks_obtained DESC) AS class_rank,
            ROW_NUMBER() OVER (PARTITION BY wg.section_id ORDER BY wg.final_gpa DESC, wg.total_marks_obtained DESC) AS section_rank
        FROM with_grade wg
    )
    SELECT
        wg.student_id,
        wg.roll_no::VARCHAR AS class_roll,
        wg.name::VARCHAR AS student_name,
        wg.father_name::VARCHAR,
        wg.mother_name::VARCHAR,
        wg.admission_no::VARCHAR,  -- এখানে admission_no হিসেবে আউটপুট দিচ্ছে
        wg.photo_url::TEXT,
        wg.subjects_json::JSONB AS subjects,
        wg.total_marks_obtained::BIGINT,
        wg.total_full_marks::BIGINT,
        wg.percentage::NUMERIC(5,2),
        wg.final_gpa::NUMERIC(3,2) AS gpa,
        wg.letter_grade::VARCHAR(5),
        COALESCE(r.section_rank, 0)::BIGINT AS section_rank,
        COALESCE(r.class_rank, 0)::BIGINT AS class_rank,
        wg.pass_fail_status::TEXT,
        COALESCE(wg.failed_subjects_json, '[]'::JSONB) AS failed_subjects
    FROM with_grade wg
    LEFT JOIN ranked r ON r.student_id = wg.student_id
    ORDER BY wg.final_gpa DESC, wg.total_marks_obtained DESC;
END;
$$;


ALTER FUNCTION public.get_tabulation_sheet(p_term_id uuid, p_class_id uuid, p_section_id uuid) OWNER TO postgres;

--
-- Name: handle_academic_year_change(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.handle_academic_year_change() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    -- যদি নতুন রেকর্ডে is_current = true হয়
    IF NEW.is_current = true AND (OLD.is_current = false OR OLD.is_current IS NULL) THEN
        
        -- পুরানো শিক্ষাবর্ষের বকেয়া ক্যারি ফরওয়ার্ড করো
        PERFORM public.carry_forward_due();
        
        -- নতুন শিক্ষাবর্ষের জন্য ইনভয়েস তৈরি করো (ঐচ্ছিক)
        PERFORM public.generate_monthly_invoices();
        
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.handle_academic_year_change() OWNER TO postgres;

--
-- Name: handle_current_staff_salary(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.handle_current_staff_salary() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF NEW.is_current = TRUE THEN
        UPDATE public.staff_salaries
        SET is_current = FALSE
        WHERE staff_id = NEW.staff_id AND id <> NEW.id;
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.handle_current_staff_salary() OWNER TO postgres;

--
-- Name: handle_new_user(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.handle_new_user() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
DECLARE
  v_requested_role text;
  v_safe_role text;
BEGIN
  v_requested_role := LOWER(COALESCE(NEW.raw_user_meta_data->>'role', 'staff'));

  -- ✅ Only valid roles from constraint (admin blocked for security)
  IF v_requested_role IN (
    'teacher',
    'staff',
    'accountant',
    'store',
    'student',
    'user'
  ) THEN
    v_safe_role := v_requested_role;
  ELSE
    -- Log warning for admin/invalid roles
    RAISE WARNING 'handle_new_user: invalid role "%" for user %, falling back to staff',
      v_requested_role, NEW.id;
    v_safe_role := 'staff';
  END IF;

  INSERT INTO public.profiles (id, email, full_name, role)
  VALUES (
    NEW.id,
    NEW.email,
    COALESCE(NEW.raw_user_meta_data->>'full_name', split_part(NEW.email, '@', 1)),
    v_safe_role
  )
  ON CONFLICT (id) DO NOTHING;

  RETURN NEW;
END;
$$;


ALTER FUNCTION public.handle_new_user() OWNER TO postgres;

--
-- Name: has_role(text[]); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.has_role(roles text[]) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'auth', 'pg_catalog'
    AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.profiles
    WHERE id = auth.uid() AND role::text = ANY(roles)
    LIMIT 1
  );
$$;


ALTER FUNCTION public.has_role(roles text[]) OWNER TO postgres;

--
-- Name: is_admin(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.is_admin() RETURNS boolean
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
DECLARE
  v_user_id uuid;
  v_role text;
  v_jwt_role text;
BEGIN
  -- service_role bypass
  v_jwt_role := current_setting('request.jwt.claim.role', true);
  IF v_jwt_role = 'service_role' THEN
    RETURN true;
  END IF;

  -- postgres superuser bypass
  IF current_user = 'postgres' THEN
    RETURN true;
  END IF;

  v_user_id := auth.uid();
  IF v_user_id IS NULL THEN
    RETURN false;
  END IF;

  SELECT role INTO v_role
  FROM public.profiles
  WHERE id = v_user_id
  LIMIT 1;

  RETURN (v_role = 'admin');
END;
$$;


ALTER FUNCTION public.is_admin() OWNER TO postgres;

--
-- Name: link_student_user(uuid, uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.link_student_user(p_student_id uuid, p_user_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
  UPDATE public.students
  SET user_id = p_user_id, updated_at = NOW()
  WHERE id = p_student_id;

  -- Also update profile with student_id reference (optional)
  UPDATE public.profiles
  SET role = 'student'
  WHERE id = p_user_id;
END;
$$;


ALTER FUNCTION public.link_student_user(p_student_id uuid, p_user_id uuid) OWNER TO postgres;

--
-- Name: lock_term_marks(uuid, uuid, uuid, uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.lock_term_marks(p_term_id uuid, p_class_id uuid, p_subject_id uuid, p_locked_by uuid) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_updated_count INTEGER;
BEGIN
    UPDATE student_marks_new
    SET 
        entry_status = 'locked',
        locked_by = p_locked_by,
        locked_at = NOW()
    WHERE term_id = p_term_id
      AND exam_subject_id IN (
          SELECT id FROM exam_subjects 
          WHERE term_id = p_term_id 
            AND class_id = p_class_id 
            AND subject_id = p_subject_id
      )
      AND entry_status = 'verified';
    
    GET DIAGNOSTICS v_updated_count = ROW_COUNT;
    RETURN v_updated_count;
END;
$$;


ALTER FUNCTION public.lock_term_marks(p_term_id uuid, p_class_id uuid, p_subject_id uuid, p_locked_by uuid) OWNER TO postgres;

--
-- Name: log_fee_assignment_changes(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.log_fee_assignment_changes() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_changes JSONB := '{}'::jsonb;
BEGIN
    IF TG_OP = 'INSERT' THEN
        INSERT INTO public.fee_assignment_history (
            assignment_id, student_id, action,
            new_structure_id, new_effective_from, new_effective_to,
            new_is_active, changed_by, reason
        ) VALUES (
            NEW.id, NEW.student_id, 'INSERT',
            NEW.fee_structure_id, NEW.effective_from, NEW.effective_to,
            NEW.is_active, auth.uid(), 'Assignment created'
        );
        RETURN NEW;
        
    ELSIF TG_OP = 'UPDATE' THEN
        IF OLD.fee_structure_id IS DISTINCT FROM NEW.fee_structure_id THEN
            v_changes = jsonb_set(v_changes, '{fee_structure_id}', 
                jsonb_build_object('old', OLD.fee_structure_id, 'new', NEW.fee_structure_id));
        END IF;
        
        IF OLD.effective_from IS DISTINCT FROM NEW.effective_from THEN
            v_changes = jsonb_set(v_changes, '{effective_from}', 
                jsonb_build_object('old', OLD.effective_from, 'new', NEW.effective_from));
        END IF;
        
        IF OLD.effective_to IS DISTINCT FROM NEW.effective_to THEN
            v_changes = jsonb_set(v_changes, '{effective_to}', 
                jsonb_build_object('old', OLD.effective_to, 'new', NEW.effective_to));
        END IF;
        
        IF OLD.is_active IS DISTINCT FROM NEW.is_active THEN
            v_changes = jsonb_set(v_changes, '{is_active}', 
                jsonb_build_object('old', OLD.is_active, 'new', NEW.is_active));
        END IF;
        
        IF v_changes != '{}'::jsonb THEN
            INSERT INTO public.fee_assignment_history (
                assignment_id, student_id, action,
                old_structure_id, new_structure_id,
                old_effective_from, new_effective_from,
                old_effective_to, new_effective_to,
                old_is_active, new_is_active, changes, changed_by
            ) VALUES (
                NEW.id, NEW.student_id, 'UPDATE',
                OLD.fee_structure_id, NEW.fee_structure_id,
                OLD.effective_from, NEW.effective_from,
                OLD.effective_to, NEW.effective_to,
                OLD.is_active, NEW.is_active, v_changes, auth.uid()
            );
        END IF;
        RETURN NEW;
        
    ELSIF TG_OP = 'DELETE' THEN
        -- ✅ FIX: assignment_id = NULL (row deleted)
        INSERT INTO public.fee_assignment_history (
            assignment_id, student_id, action,
            old_structure_id, old_effective_from, old_effective_to,
            old_is_active, changed_by, reason
        ) VALUES (
            NULL, OLD.student_id, 'DELETE',
            OLD.fee_structure_id, OLD.effective_from, OLD.effective_to,
            OLD.is_active, auth.uid(), 'Assignment deleted'
        );
        RETURN OLD;
    END IF;
    
    RETURN NULL;
END;
$$;


ALTER FUNCTION public.log_fee_assignment_changes() OWNER TO postgres;

--
-- Name: log_salary_version_history(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.log_salary_version_history() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    IF (TG_OP = 'UPDATE' AND OLD.total_salary IS DISTINCT FROM NEW.total_salary) THEN
        INSERT INTO salary_version_history (
            salary_id,
            staff_id,
            old_total,
            new_total,
            changed_by,
            change_reason
        ) VALUES (
            NEW.id,
            NEW.staff_id,
            OLD.total_salary,
            NEW.total_salary,
            auth.uid(),
            'Salary updated'
        );
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.log_salary_version_history() OWNER TO postgres;

--
-- Name: notify_due_changes(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.notify_due_changes() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
  PERFORM pg_notify(
    'due_changes',
    JSON_BUILD_OBJECT(
      'table', TG_TABLE_NAME,
      'operation', TG_OP,
      'student_id', COALESCE(NEW.student_id, OLD.student_id),
      'timestamp', NOW()
    )::TEXT
  );
  RETURN NEW;
END;
$$;


ALTER FUNCTION public.notify_due_changes() OWNER TO postgres;

--
-- Name: populate_student_fee_dues_from_transactions(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.populate_student_fee_dues_from_transactions() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_count INT := 0;
    v_errors JSONB := '[]'::JSONB;
    v_record RECORD;
    v_academic_year_id UUID;
    v_month TEXT;
    v_category_id UUID;
    v_student_id UUID;
BEGIN
    -- Get current academic year
    SELECT id INTO v_academic_year_id
    FROM public.academic_years
    WHERE is_current = TRUE
    LIMIT 1;
    
    IF v_academic_year_id IS NULL THEN
        RAISE EXCEPTION 'No current academic year found';
    END IF;
    
    -- Loop through fee_transactions with due_amount
    FOR v_record IN
        SELECT 
            ft.student_id,
            ft.category_id,
            ft.month,
            ft.due_amount,
            ft.amount,
            ft.paid_amount,
            ft.status,
            ft.due_date,
            ft.discount,
            ft.fine
        FROM public.fee_transactions ft
        WHERE ft.due_amount > 0
          AND ft.status != 'cancelled'
          AND ft.student_id IS NOT NULL
        ORDER BY ft.student_id, ft.month
    LOOP
        BEGIN
            v_student_id := v_record.student_id;
            v_category_id := v_record.category_id;
            v_month := v_record.month;
            
            -- Insert or update into student_fee_dues
            INSERT INTO public.student_fee_dues (
                student_id,
                category_id,
                academic_year_id,
                month,
                expected_amount,
                paid_amount,
                due_amount,
                discount_amount,
                fine_amount,
                status,
                due_date,
                paid_date,
                is_advance,
                created_at,
                updated_at
            ) VALUES (
                v_student_id,
                v_category_id,
                v_academic_year_id,
                v_month,
                v_record.amount,
                v_record.paid_amount,
                v_record.due_amount,
                COALESCE(v_record.discount, 0),
                COALESCE(v_record.fine, 0),
                CASE 
                    WHEN v_record.due_amount <= 0 THEN 'paid'
                    WHEN v_record.paid_amount > 0 THEN 'partial'
                    WHEN v_record.due_date < CURRENT_DATE THEN 'overdue'
                    ELSE 'pending'
                END,
                v_record.due_date,
                CASE WHEN v_record.due_amount <= 0 THEN CURRENT_DATE ELSE NULL END,
                FALSE,
                NOW(),
                NOW()
            )
            ON CONFLICT (student_id, category_id, month, academic_year_id) DO UPDATE SET
                expected_amount = EXCLUDED.expected_amount,
                paid_amount = EXCLUDED.paid_amount,
                due_amount = EXCLUDED.due_amount,
                discount_amount = EXCLUDED.discount_amount,
                fine_amount = EXCLUDED.fine_amount,
                status = EXCLUDED.status,
                due_date = EXCLUDED.due_date,
                updated_at = NOW();
            
            v_count := v_count + 1;
            
        EXCEPTION WHEN OTHERS THEN
            v_errors := v_errors || jsonb_build_object(
                'student_id', v_record.student_id,
                'month', v_record.month,
                'error', SQLERRM
            );
        END;
    END LOOP;
    
    RETURN jsonb_build_object(
        'total_processed', v_count,
        'errors', v_errors
    );
END;
$$;


ALTER FUNCTION public.populate_student_fee_dues_from_transactions() OWNER TO postgres;

--
-- Name: prevent_role_escalation(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.prevent_role_escalation() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
  v_caller_role text;
  v_jwt_role text;
BEGIN
  v_jwt_role := current_setting('request.jwt.claim.role', true);

  IF v_jwt_role = 'service_role' OR v_jwt_role IS NULL OR v_jwt_role = '' THEN
    RETURN NEW;
  END IF;

  IF OLD.role IS DISTINCT FROM NEW.role THEN
    SELECT role INTO v_caller_role FROM public.profiles WHERE id = auth.uid();
    IF v_caller_role IS DISTINCT FROM 'admin' THEN
      RAISE EXCEPTION 'Role change not permitted';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;


ALTER FUNCTION public.prevent_role_escalation() OWNER TO postgres;

--
-- Name: preview_carry_forward(uuid, uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.preview_carry_forward(p_source_year_id uuid, p_target_year_id uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE
    AS $$
DECLARE
  v_result jsonb;
BEGIN
  SELECT jsonb_build_object(
    'source_year', (SELECT year_name FROM public.academic_years WHERE id = p_source_year_id),
    'target_year', (SELECT year_name FROM public.academic_years WHERE id = p_target_year_id),
    'total_students_with_due', (
      SELECT COUNT(DISTINCT sfd.student_id)
      FROM public.student_fee_dues sfd
      WHERE sfd.academic_year_id = p_source_year_id
        AND sfd.due_amount > 0
        AND sfd.student_id IN (
          SELECT id FROM public.students 
          WHERE academic_year_id = p_source_year_id 
          AND status = 'active'
        )
    ),
    'total_due_amount', (
      SELECT COALESCE(SUM(sfd.due_amount), 0)
      FROM public.student_fee_dues sfd
      WHERE sfd.academic_year_id = p_source_year_id
        AND sfd.due_amount > 0
        AND sfd.student_id IN (
          SELECT id FROM public.students 
          WHERE academic_year_id = p_source_year_id 
          AND status = 'active'
        )
    ),
    'students_with_dues', (
      SELECT jsonb_agg(jsonb_build_object(
        'student_id', s.id,
        'student_name', s.name,
        'class_name', c.name,
        'total_due', (SELECT SUM(sfd2.due_amount) FROM public.student_fee_dues sfd2 
                      WHERE sfd2.student_id = s.id AND sfd2.academic_year_id = p_source_year_id),
        'status', s.status
      ))
      FROM public.students s
      LEFT JOIN public.classes c ON c.id = s.class_id
      WHERE s.academic_year_id = p_source_year_id
        AND s.status = 'active'
        AND EXISTS (
          SELECT 1 FROM public.student_fee_dues sfd3
          WHERE sfd3.student_id = s.id 
            AND sfd3.academic_year_id = p_source_year_id
            AND sfd3.due_amount > 0
        )
    ),
    'excluded_students', (
      SELECT jsonb_agg(jsonb_build_object(
        'student_id', s.id,
        'student_name', s.name,
        'status', s.status
      ))
      FROM public.students s
      WHERE s.academic_year_id = p_source_year_id
        AND s.status != 'active'
    )
  ) INTO v_result;
  
  RETURN v_result;
END;
$$;


ALTER FUNCTION public.preview_carry_forward(p_source_year_id uuid, p_target_year_id uuid) OWNER TO postgres;

--
-- Name: preview_finance_rollover(uuid, uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.preview_finance_rollover(p_source_year_id uuid, p_target_year_id uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE
    AS $$
DECLARE
  v_source_start date;
  v_source_end date;
  v_target_start date;
  v_result jsonb;
BEGIN
  SELECT start_date, end_date INTO v_source_start, v_source_end
  FROM public.financial_years WHERE id = p_source_year_id;
  
  SELECT start_date INTO v_target_start
  FROM public.financial_years WHERE id = p_target_year_id;
  
  IF v_source_start IS NULL OR v_target_start IS NULL THEN
    RAISE EXCEPTION 'Financial year not found';
  END IF;
  
  SELECT jsonb_build_object(
    'source_year', (SELECT year_name FROM public.financial_years WHERE id = p_source_year_id),
    'target_year', (SELECT year_name FROM public.financial_years WHERE id = p_target_year_id),
    'source_start', v_source_start,
    'source_end', v_source_end,
    'target_start', v_target_start,
    'total_accounts', (SELECT COUNT(*) FROM public.financial_accounts WHERE is_active = true),
    'total_balance', (
      SELECT COALESCE(SUM(current_balance), 0)
      FROM public.financial_accounts
      WHERE is_active = true
    ),
    'accounts', (
      SELECT jsonb_agg(jsonb_build_object(
        'account_id', fa.id,
        'account_name', fa.account_name,
        'account_type', fa.account_type,
        'account_category', fa.account_category,
        'current_balance', fa.current_balance,
        'is_balance_sheet', fa.is_balance_sheet,
        'has_opening_voucher', EXISTS (
          SELECT 1 FROM public.vouchers v
          WHERE v.financial_account_id = fa.id
            AND v.voucher_date = v_target_start
            AND v.narration LIKE 'Opening Balance%'
        )
      ) ORDER BY fa.account_category, fa.account_name)
      FROM public.financial_accounts fa
      WHERE fa.is_active = true
    )
  ) INTO v_result;
  
  RETURN v_result;
END;
$$;


ALTER FUNCTION public.preview_finance_rollover(p_source_year_id uuid, p_target_year_id uuid) OWNER TO postgres;

--
-- Name: preview_inventory_rollover(uuid, uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.preview_inventory_rollover(p_source_year_id uuid, p_target_year_id uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE
    AS $$
DECLARE
  v_result jsonb;
BEGIN
  SELECT jsonb_build_object(
    'source_year', (SELECT year_name FROM public.academic_years WHERE id = p_source_year_id),
    'target_year', (SELECT year_name FROM public.academic_years WHERE id = p_target_year_id),
    'total_items', (SELECT COUNT(*) FROM public.inventory_items WHERE is_active = true),
    'total_stock_value', (
      SELECT COALESCE(SUM(current_stock * purchase_price), 0)
      FROM public.inventory_items
      WHERE is_active = true
    ),
    'items_with_stock', (
      SELECT COUNT(*) FROM public.inventory_items
      WHERE is_active = true AND current_stock > 0
    ),
    'items', (
      SELECT jsonb_agg(jsonb_build_object(
        'item_id', i.id,
        'item_code', i.item_code,
        'name', i.name,
        'category_id', i.category_id,
        'current_stock', i.current_stock,
        'unit', i.unit,
        'purchase_price', i.purchase_price,
        'stock_value', (i.current_stock * i.purchase_price),
        'has_opening_movement', EXISTS (
          SELECT 1 FROM public.inventory_stock_movements m
          WHERE m.item_id = i.id 
            AND m.academic_year_id = p_target_year_id
            AND m.movement_type = 'opening'
        )
      ) ORDER BY i.name)
      FROM public.inventory_items i
      WHERE i.is_active = true
    )
  ) INTO v_result;
  
  RETURN v_result;
END;
$$;


ALTER FUNCTION public.preview_inventory_rollover(p_source_year_id uuid, p_target_year_id uuid) OWNER TO postgres;

--
-- Name: preview_promotion_and_dues(uuid, uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.preview_promotion_and_dues(p_source_year_id uuid, p_target_year_id uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE
    AS $$
DECLARE
  v_result jsonb;
BEGIN
  SELECT jsonb_build_object(
    'source_year', (SELECT year_name FROM public.academic_years WHERE id = p_source_year_id),
    'target_year', (SELECT year_name FROM public.academic_years WHERE id = p_target_year_id),
    'total_active_students', (
      SELECT COUNT(*) FROM public.students 
      WHERE academic_year_id = p_source_year_id AND status = 'active'
    ),
    'total_students_with_due', (
      SELECT COUNT(DISTINCT sfd.student_id)
      FROM public.student_fee_dues sfd
      JOIN public.students s ON s.id = sfd.student_id
      WHERE sfd.academic_year_id = p_source_year_id
        AND sfd.due_amount > 0
        AND s.status = 'active'
    ),
    'total_due_amount', (
      SELECT COALESCE(SUM(sfd.due_amount), 0)
      FROM public.student_fee_dues sfd
      JOIN public.students s ON s.id = sfd.student_id
      WHERE sfd.academic_year_id = p_source_year_id
        AND sfd.due_amount > 0
        AND s.status = 'active'
    ),
    'students', (
      SELECT jsonb_agg(jsonb_build_object(
        'student_id', s.id,
        'student_name', s.name,
        'admission_no', s.student_id,
        'class_id', s.class_id,
        'class_name', c.name,
        'section_id', s.section_id,
        'section_name', sec.name,
        'class_roll', s.class_roll,
        'status', s.status,
        'total_due', COALESCE(
          (SELECT SUM(sfd2.due_amount) 
           FROM public.student_fee_dues sfd2 
           WHERE sfd2.student_id = s.id 
             AND sfd2.academic_year_id = p_source_year_id),
          0
        )
      ) ORDER BY c.numeric_order, s.class_roll)
      FROM public.students s
      LEFT JOIN public.classes c ON c.id = s.class_id
      LEFT JOIN public.sections sec ON sec.id = s.section_id
      WHERE s.academic_year_id = p_source_year_id
        AND s.status = 'active'
    ),
    'excluded_students', (
      SELECT jsonb_agg(jsonb_build_object(
        'student_id', s.id,
        'student_name', s.name,
        'status', s.status
      ))
      FROM public.students s
      WHERE s.academic_year_id = p_source_year_id
        AND s.status != 'active'
    )
  ) INTO v_result;
  
  RETURN v_result;
END;
$$;


ALTER FUNCTION public.preview_promotion_and_dues(p_source_year_id uuid, p_target_year_id uuid) OWNER TO postgres;

--
-- Name: preview_staff_salary_rollover(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.preview_staff_salary_rollover() RETURNS jsonb
    LANGUAGE plpgsql STABLE
    AS $$
DECLARE
  v_result jsonb;
BEGIN
  SELECT jsonb_build_object(
    'total_active_staff', (
      SELECT COUNT(*) FROM public.staff WHERE status = 'active'
    ),
    'staff_with_structure', (
      SELECT COUNT(DISTINCT s.id)
      FROM public.staff s
      JOIN public.staff_salaries ss ON ss.staff_id = s.id AND ss.is_current = true
      WHERE s.status = 'active'
    ),
    'staff_without_structure', (
      SELECT COUNT(*) FROM public.staff s
      WHERE s.status = 'active'
        AND NOT EXISTS (
          SELECT 1 FROM public.staff_salaries ss 
          WHERE ss.staff_id = s.id AND ss.is_current = true
        )
    ),
    'total_monthly_salary', (
      SELECT COALESCE(SUM(ss.total_salary), 0)
      FROM public.staff_salaries ss
      JOIN public.staff s ON s.id = ss.staff_id
      WHERE ss.is_current = true AND s.status = 'active'
    ),
    'staff_list', (
      SELECT jsonb_agg(jsonb_build_object(
        'staff_id', s.id,
        'name', s.name,
        'designation', s.designation,
        'structure_id', ss.id,
        'basic', ss.basic,
        'total_salary', ss.total_salary,
        'effective_from', ss.effective_from,
        'has_structure', ss.id IS NOT NULL
      ) ORDER BY s.name)
      FROM public.staff s
      LEFT JOIN public.staff_salaries ss 
        ON ss.staff_id = s.id AND ss.is_current = true
      WHERE s.status = 'active'
    )
  ) INTO v_result;
  
  RETURN v_result;
END;
$$;


ALTER FUNCTION public.preview_staff_salary_rollover() OWNER TO postgres;

--
-- Name: process_advance_payment_manual(uuid, numeric, character varying, character varying); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.process_advance_payment_manual(p_student_id uuid, p_amount numeric, p_payment_method character varying, p_receipt_no character varying) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_current_month INT;
    v_next_month INT;
    v_advance_amount NUMERIC;
    v_invoice_id UUID;
    v_academic_year_id UUID;
BEGIN
    v_current_month := EXTRACT(MONTH FROM CURRENT_DATE);
    v_next_month := v_current_month + 1;
    v_advance_amount := p_amount - 1630;
    
    -- Academic Year পাওয়া
    SELECT academic_year_id INTO v_academic_year_id
    FROM public.fee_student_assignments 
    WHERE student_id = p_student_id AND is_active = true 
    LIMIT 1;
    
    -- অ্যাডভান্স ব্যালেন্স ইনসার্ট/আপডেট
    INSERT INTO public.advance_payments (student_id, amount, remaining_balance)
    VALUES (p_student_id, v_advance_amount, v_advance_amount)
    ON CONFLICT (id) DO UPDATE
    SET remaining_balance = advance_payments.remaining_balance + v_advance_amount,
        updated_at = NOW()
    WHERE advance_payments.student_id = p_student_id;
    
    -- অ্যাডভান্স ইনভয়েস তৈরি
    INSERT INTO public.fee_invoices (
        student_id,
        academic_year_id,
        month,
        amount,
        total,
        paid_amount,
        due_amount,
        status,
        due_date,
        is_advance_invoice,
        created_at,
        updated_at
    ) VALUES (
        p_student_id,
        v_academic_year_id,
        v_next_month,
        v_advance_amount,
        v_advance_amount,
        0,
        v_advance_amount,
        'pending',
        CURRENT_DATE + INTERVAL '15 days',
        true,
        NOW(),
        NOW()
    ) RETURNING id INTO v_invoice_id;
    
    RETURN JSONB_BUILD_OBJECT(
        'success', true,
        'invoice_id', v_invoice_id,
        'advance_amount', v_advance_amount,
        'next_month', v_next_month
    );
END;
$$;


ALTER FUNCTION public.process_advance_payment_manual(p_student_id uuid, p_amount numeric, p_payment_method character varying, p_receipt_no character varying) OWNER TO postgres;

--
-- Name: process_fee_payment(uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.process_fee_payment(p_payment_id uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_payment RECORD;
    v_student_id UUID;
    v_academic_year_id UUID;
    v_academic_year RECORD;
    v_payment_date DATE;
    v_amount NUMERIC;
    v_discount_amount NUMERIC;
    v_fine_amount NUMERIC;
    v_net_amount NUMERIC;
    v_payment_month TEXT;
    v_remaining_amount NUMERIC;
    v_allocated_amount NUMERIC;
    v_due_record RECORD;
    v_total_allocated NUMERIC := 0;
    v_result JSONB := '[]'::JSONB;
    v_allocations JSONB;
    v_alloc_record RECORD;
    v_category_id UUID;
    v_requested_amount NUMERIC;
    v_has_allocations BOOLEAN := FALSE;
    v_advance_month DATE;
    v_advance_month_end DATE;
    v_category_monthly_amount NUMERIC;
    v_category_frequency TEXT;
    v_category_custom_schedule JSONB;
    v_category_due_day INT;
    v_has_one_time BOOLEAN := FALSE;
BEGIN
    -- ══════════════════════════════════════════════════════════════
    -- STEP 0: Load payment + allocations
    -- ══════════════════════════════════════════════════════════════
    SELECT 
        fp.*,
        COALESCE(fp.discount_amount, 0) as discount_amount,
        COALESCE(fp.fine_amount, 0) as fine_amount,
        COALESCE(fp.paid_amount, fp.amount) as paid_amount
    INTO v_payment
    FROM public.fee_payments fp
    WHERE fp.id = p_payment_id
    FOR UPDATE;
    
    IF v_payment IS NULL THEN
        RAISE EXCEPTION 'Payment not found: %', p_payment_id;
    END IF;
    
    v_student_id := v_payment.student_id;
    v_payment_date := COALESCE(v_payment.payment_date, CURRENT_DATE);
    v_amount := v_payment.amount;
    v_discount_amount := v_payment.discount_amount;
    v_fine_amount := v_payment.fine_amount;
    v_net_amount := v_amount - v_discount_amount + v_fine_amount;
    v_payment_month := TO_CHAR(v_payment_date, 'YYYY-MM');
    v_remaining_amount := v_net_amount;
    v_allocations := v_payment.allocations;
    
    -- ══════════════════════════════════════════════════════════════
    -- STEP 1: Get academic year (with one_time fee exemption)
    -- ══════════════════════════════════════════════════════════════
    -- প্রথমে ছাত্রের শিক্ষাবর্ষ নিন
    SELECT academic_year_id INTO v_academic_year_id
    FROM public.students
    WHERE id = v_student_id;
    
    IF v_academic_year_id IS NULL THEN
        RAISE EXCEPTION 'Student % has no academic year assigned', v_student_id;
    END IF;
    
    -- চেক করুন পেমেন্টে one_time ফি আছে কি না
    IF v_allocations IS NOT NULL 
       AND jsonb_typeof(v_allocations) = 'array' 
       AND jsonb_array_length(v_allocations) > 0 THEN
        SELECT EXISTS (
            SELECT 1
            FROM jsonb_array_elements(v_allocations) AS a
            JOIN public.fee_categories fc ON fc.id = (a->>'category_id')::uuid
            WHERE fc.frequency = 'one_time'
        ) INTO v_has_one_time;
    END IF;
    
    -- যদি one_time না থাকে, তাহলে effective_from চেক করুন
    IF NOT v_has_one_time THEN
        IF NOT EXISTS (
            SELECT 1 FROM public.fee_student_assignments
            WHERE student_id = v_student_id
              AND academic_year_id = v_academic_year_id
              AND is_active = TRUE
              AND effective_from <= v_payment_date
              AND (effective_to IS NULL OR effective_to >= v_payment_date)
        ) THEN
            RAISE EXCEPTION 'Student fees for year % not yet applicable. Effective from: %', 
                v_academic_year_id,
                (SELECT effective_from FROM public.fee_student_assignments 
                 WHERE student_id = v_student_id AND academic_year_id = v_academic_year_id LIMIT 1);
        END IF;
    END IF;
    
    SELECT * INTO v_academic_year 
    FROM public.academic_years 
    WHERE id = v_academic_year_id;
    
    -- ══════════════════════════════════════════════════════════════
    -- STEP 2: Clean previous allocations
    -- ══════════════════════════════════════════════════════════════
    DELETE FROM public.payment_allocations WHERE payment_id = p_payment_id;
    
    -- ══════════════════════════════════════════════════════════════
    -- STEP 3: Check if frontend sent allocations
    -- ══════════════════════════════════════════════════════════════
    IF v_allocations IS NOT NULL 
       AND jsonb_typeof(v_allocations) = 'array' 
       AND jsonb_array_length(v_allocations) > 0 THEN
        v_has_allocations := TRUE;
    END IF;
    
    -- ══════════════════════════════════════════════════════════════
    -- BRANCH A: CATEGORY-BASED ALLOCATION
    -- ══════════════════════════════════════════════════════════════
    IF v_has_allocations THEN
        FOR v_alloc_record IN 
            SELECT 
                (value->>'category_id')::uuid AS category_id,
                (value->>'amount')::numeric AS amount
            FROM jsonb_array_elements(v_allocations)
        LOOP
            v_category_id := v_alloc_record.category_id;
            v_requested_amount := v_alloc_record.amount;
            
            CONTINUE WHEN v_requested_amount <= 0.01;
            EXIT WHEN v_remaining_amount <= 0.01;
            
            v_requested_amount := LEAST(v_requested_amount, v_remaining_amount);
            
            -- ─────────────────────────────────────────────────────────
            -- PHASE 1: Clear existing dues (month ASC)
            -- ─────────────────────────────────────────────────────────
            FOR v_due_record IN
                SELECT *
                FROM public.student_fee_dues
                WHERE student_id = v_student_id
                    AND academic_year_id = v_academic_year_id
                    AND category_id = v_category_id
                    AND due_amount > 0
                ORDER BY month ASC, due_date ASC
            LOOP
                EXIT WHEN v_requested_amount <= 0.01;
                
                v_allocated_amount := LEAST(v_requested_amount, v_due_record.due_amount);
                
                IF v_allocated_amount > 0 THEN
                    INSERT INTO public.payment_allocations (
                        payment_id, category_id, amount, month, allocation_type
                    ) VALUES (
                        p_payment_id, v_due_record.category_id, v_allocated_amount,
                        v_due_record.month, 'due'
                    );
                    
                    UPDATE public.student_fee_dues
                    SET 
                        paid_amount = paid_amount + v_allocated_amount,
                        due_amount = GREATEST(0, due_amount - v_allocated_amount),
                        status = CASE 
                            WHEN due_amount - v_allocated_amount <= 0 THEN 'paid'
                            ELSE 'partial'
                        END,
                        updated_at = NOW()
                    WHERE id = v_due_record.id;
                    
                    v_requested_amount := v_requested_amount - v_allocated_amount;
                    v_remaining_amount := v_remaining_amount - v_allocated_amount;
                    v_total_allocated := v_total_allocated + v_allocated_amount;
                    
                    v_result := v_result || jsonb_build_object(
                        'category_id', v_due_record.category_id,
                        'month', v_due_record.month,
                        'amount', v_allocated_amount,
                        'type', 'due'
                    );
                END IF;
            END LOOP;
            
            -- ─────────────────────────────────────────────────────────
            -- PHASE 2: Advance (same category, same academic year)
            -- ─────────────────────────────────────────────────────────
            IF v_requested_amount > 0.01 THEN
                SELECT 
                    fc.frequency, 
                    fc.custom_schedule, 
                    fc.due_day
                INTO v_category_frequency, v_category_custom_schedule, v_category_due_day
                FROM public.fee_categories fc
                WHERE fc.id = v_category_id;
                
                SELECT fsi.amount INTO v_category_monthly_amount
                FROM public.fee_student_assignments fsa
                JOIN public.fee_structure_items fsi ON fsi.fee_structure_id = fsa.fee_structure_id
                WHERE fsa.student_id = v_student_id
                  AND fsa.academic_year_id = v_academic_year_id
                  AND fsa.is_active = TRUE
                  AND fsi.category_id = v_category_id
                LIMIT 1;
                
                IF v_category_monthly_amount IS NULL OR v_category_monthly_amount <= 0 THEN
                    v_category_monthly_amount := 0;
                END IF;
                
                v_advance_month := (v_payment_month || '-01')::DATE + INTERVAL '1 month';
                v_advance_month_end := v_academic_year.end_date;
                
                WHILE v_advance_month <= v_advance_month_end 
                      AND v_requested_amount > 0.01 
                LOOP
                    DECLARE
                        v_month_text TEXT := TO_CHAR(v_advance_month, 'YYYY-MM');
                        v_month_num INT := EXTRACT(MONTH FROM v_advance_month)::INT;
                        v_expected NUMERIC := 0;
                        v_alloc NUMERIC := 0;
                    BEGIN
                        IF v_category_frequency = 'monthly' THEN
                            v_expected := v_category_monthly_amount;
                        ELSIF v_category_frequency = 'custom' THEN
                            IF v_category_custom_schedule IS NOT NULL 
                               AND v_category_custom_schedule ? 'months' 
                               AND EXISTS (
                                   SELECT 1 
                                   FROM jsonb_array_elements_text(v_category_custom_schedule->'months') m
                                   WHERE m::int = v_month_num
                               ) THEN
                                IF v_category_custom_schedule ? 'amount_per_month' THEN
                                    v_expected := (v_category_custom_schedule->>'amount_per_month')::numeric;
                                ELSE
                                    v_expected := v_category_monthly_amount;
                                END IF;
                            END IF;
                        ELSIF v_category_frequency = 'yearly' THEN
                            IF v_month_num = EXTRACT(MONTH FROM v_academic_year.start_date)::int THEN
                                v_expected := v_category_monthly_amount;
                            END IF;
                        ELSIF v_category_frequency = 'quarterly' THEN
                            IF v_month_num IN (1, 4, 7, 10) THEN
                                v_expected := v_category_monthly_amount;
                            END IF;
                        END IF;
                        
                        IF v_expected > 0 THEN
                            v_alloc := LEAST(v_requested_amount, v_expected);
                            
                            IF v_alloc > 0 THEN
                                INSERT INTO public.payment_allocations (
                                    payment_id, category_id, amount, month, allocation_type
                                ) VALUES (
                                    p_payment_id, v_category_id, v_alloc, v_month_text, 'advance'
                                );
                                
                                v_requested_amount := v_requested_amount - v_alloc;
                                v_remaining_amount := v_remaining_amount - v_alloc;
                                v_total_allocated := v_total_allocated + v_alloc;
                                
                                v_result := v_result || jsonb_build_object(
                                    'category_id', v_category_id,
                                    'month', v_month_text,
                                    'amount', v_alloc,
                                    'type', 'advance'
                                );
                            END IF;
                        END IF;
                    END;
                    
                    v_advance_month := v_advance_month + INTERVAL '1 month';
                END LOOP;
            END IF;
            
            -- ─────────────────────────────────────────────────────────
            -- PHASE 3: Carry forward to next academic year
            -- ─────────────────────────────────────────────────────────
            IF v_requested_amount > 0.01 THEN
                INSERT INTO public.student_fee_advance (
                    student_id, category_id, payment_id, amount, remaining_balance,
                    source_academic_year_id, status
                ) VALUES (
                    v_student_id, v_category_id, p_payment_id, v_requested_amount, v_requested_amount,
                    v_academic_year_id, 'pending'
                );
                
                v_result := v_result || jsonb_build_object(
                    'category_id', v_category_id,
                    'month', NULL,
                    'amount', v_requested_amount,
                    'type', 'carry_forward'
                );
                
                v_remaining_amount := v_remaining_amount - v_requested_amount;
                v_total_allocated := v_total_allocated + v_requested_amount;
                v_requested_amount := 0;
            END IF;
        END LOOP;
    END IF;
    
    -- ══════════════════════════════════════════════════════════════
    -- STEP 4: Update fee_payments
    -- ══════════════════════════════════════════════════════════════
    UPDATE public.fee_payments
    SET paid_amount = v_total_allocated,
        updated_at = NOW()
    WHERE id = p_payment_id;
    
    -- ══════════════════════════════════════════════════════════════
    -- STEP 5: Fee transaction
    -- ══════════════════════════════════════════════════════════════
    DELETE FROM public.fee_transactions WHERE receipt_no = v_payment.receipt_no;
    
    INSERT INTO public.fee_transactions (
        student_id, category_id, amount, paid_amount, payment_date,
        payment_method, receipt_no, status, due_date, due_amount,
        discount, fine, fee_structure_id, month, created_at, updated_at
    ) VALUES (
        v_student_id, NULL, v_amount, v_total_allocated, v_payment_date,
        v_payment.payment_method, v_payment.receipt_no,
        CASE 
            WHEN v_total_allocated >= v_amount THEN 'paid'
            WHEN v_total_allocated > 0 THEN 'partial'
            ELSE 'pending'
        END,
        v_payment_date + INTERVAL '15 days',
        GREATEST(0, v_amount - v_total_allocated),
        v_discount_amount, v_fine_amount,
        (SELECT fee_structure_id FROM public.fee_student_assignments 
         WHERE student_id = v_student_id AND is_active = TRUE LIMIT 1),
        v_payment_month, NOW(), NOW()
    );
    
    RETURN jsonb_build_object(
        'success', TRUE,
        'payment_id', p_payment_id,
        'total_amount', v_amount,
        'total_allocated', v_total_allocated,
        'remaining', v_remaining_amount,
        'has_allocations', v_has_allocations,
        'has_one_time', v_has_one_time,
        'details', v_result
    );
END;
$$;


ALTER FUNCTION public.process_fee_payment(p_payment_id uuid) OWNER TO postgres;

--
-- Name: process_partial_payment(uuid, numeric, character varying, character varying); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.process_partial_payment(p_invoice_id uuid, p_amount numeric, p_payment_method character varying, p_receipt_no character varying) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_invoice RECORD;
    v_new_due NUMERIC;
    v_new_status VARCHAR;
    v_payment_id UUID;
BEGIN
    SELECT * INTO v_invoice FROM public.fee_invoices WHERE id = p_invoice_id FOR UPDATE;
    IF NOT FOUND THEN
        RETURN JSONB_BUILD_OBJECT('success', false, 'error', 'Invoice not found');
    END IF;
    
    v_new_due := GREATEST(0, v_invoice.due_amount - p_amount);
    v_new_status := CASE 
        WHEN v_new_due <= 0 THEN 'paid'
        WHEN p_amount > 0 THEN 'partial'
        ELSE 'pending'
    END;
    
    INSERT INTO public.fee_payments (student_id, amount, payment_method, receipt_no, payment_date, fee_transaction_id)
    VALUES (v_invoice.student_id, p_amount, p_payment_method, p_receipt_no, NOW(), p_invoice_id)
    RETURNING id INTO v_payment_id;
    
    UPDATE public.fee_invoices
    SET paid_amount = paid_amount + p_amount,
        due_amount = v_new_due,
        status = v_new_status,
        version = version + 1,
        updated_at = NOW()
    WHERE id = p_invoice_id;
    
    RETURN JSONB_BUILD_OBJECT('success', true, 'payment_id', v_payment_id, 'remaining_due', v_new_due, 'status', v_new_status);
END;
$$;


ALTER FUNCTION public.process_partial_payment(p_invoice_id uuid, p_amount numeric, p_payment_method character varying, p_receipt_no character varying) OWNER TO postgres;

--
-- Name: publish_term_results(uuid, uuid, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.publish_term_results(p_term_id uuid, p_published_by uuid, p_notes text DEFAULT NULL::text) RETURNS TABLE(success boolean, message text, published_count integer)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_published_count INTEGER;
BEGIN
    -- Update all compiled_results for this term
    UPDATE public.compiled_results
    SET 
        is_published = TRUE,
        published_at = NOW()
    WHERE term_id = p_term_id
        AND result_status IN ('generated', 'published')
        AND (is_published = FALSE OR is_published IS NULL);
    
    GET DIAGNOSTICS v_published_count = ROW_COUNT;
    
    -- Update term status
    UPDATE public.exam_terms 
    SET result_status = 'published' 
    WHERE id = p_term_id;
    
    -- Return success
    RETURN QUERY SELECT TRUE, format('Successfully published %s results', v_published_count), v_published_count;
    
EXCEPTION WHEN OTHERS THEN
    RETURN QUERY SELECT FALSE, SQLERRM, 0;
END;
$$;


ALTER FUNCTION public.publish_term_results(p_term_id uuid, p_published_by uuid, p_notes text) OWNER TO postgres;

--
-- Name: queue_staff_auth_creation(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.queue_staff_auth_creation() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
DECLARE
    v_email text;
    v_role text;
BEGIN
    -- Skip if staff already has user_id (linked auth)
    IF NEW.user_id IS NOT NULL THEN
        RETURN NEW;
    END IF;

    -- Generate email (fallback: employee_id or name @kindererp.local)
    v_email := COALESCE(
        NULLIF(TRIM(NEW.email), ''),
        LOWER(COALESCE(NULLIF(NEW.employee_id, ''), NEW.name)) || '@kindererp.local'
    );

    -- Sanitize role — only allow teacher/staff/accountant/store
    v_role := LOWER(COALESCE(NEW.role, 'teacher'));
    IF v_role NOT IN ('teacher', 'staff', 'accountant', 'store') THEN
        v_role := 'staff';
    END IF;

    -- Queue (ON CONFLICT skip — duplicate হলে ignore)
    INSERT INTO public.pending_auth_creation (
        entity_type, entity_id, email, full_name, role
    ) VALUES (
        'staff', NEW.id, v_email, NEW.name, v_role
    )
    ON CONFLICT DO NOTHING;

    RETURN NEW;
EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'queue_staff_auth_creation failed for staff %: %', NEW.id, SQLERRM;
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.queue_staff_auth_creation() OWNER TO postgres;

--
-- Name: queue_student_auth_creation(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.queue_student_auth_creation() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
DECLARE
    v_email text;
BEGIN
    -- Skip if student already has user_id
    IF NEW.user_id IS NOT NULL THEN
        RETURN NEW;
    END IF;

    -- Generate email (fallback: student_id @kindererp.local)
    v_email := COALESCE(
        NULLIF(TRIM(NEW.email), ''),
        LOWER(NEW.student_id) || '@kindererp.local'
    );

    INSERT INTO public.pending_auth_creation (
        entity_type, entity_id, email, full_name, role
    ) VALUES (
        'student', NEW.id, v_email, NEW.name, 'student'
    )
    ON CONFLICT DO NOTHING;

    RETURN NEW;
EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'queue_student_auth_creation failed for student %: %', NEW.id, SQLERRM;
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.queue_student_auth_creation() OWNER TO postgres;

--
-- Name: resync_all_finance_data(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.resync_all_finance_data() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
  v_fee_count      int := 0;
  v_sale_count     int := 0;
  v_purchase_count int := 0;
  v_salary_count   int := 0;
  v_acc_count      int := 0;
  r RECORD;
BEGIN
  -- Re-run all backfills
  INSERT INTO public.finance_transactions (
    type, head_id, account_id, amount, date, description,
    payment_mode, reference, source_type, source_id, reference_id, created_at
  )
  SELECT 'income',
    (SELECT id FROM public.income_heads WHERE code='INC-FEE' LIMIT 1),
    public.fn_default_cash_account(),
    fp.amount, COALESCE(fp.payment_date::date, CURRENT_DATE),
    'Fee Payment (Receipt: '||fp.receipt_no||')',
    COALESCE(fp.payment_method,'cash'), fp.receipt_no,
    'fee_payment', fp.id::text, fp.id::text, fp.created_at
  FROM public.fee_payments fp
  WHERE NOT EXISTS (
    SELECT 1 FROM public.finance_transactions ft
    WHERE ft.source_type='fee_payment' AND ft.source_id=fp.id::text
  );
  GET DIAGNOSTICS v_fee_count = ROW_COUNT;

  INSERT INTO public.finance_transactions (
    type, head_id, account_id, amount, date, description,
    payment_mode, reference, source_type, source_id, reference_id, created_at
  )
  SELECT 'income',
    (SELECT id FROM public.income_heads WHERE code='INC-INV-SALE' LIMIT 1),
    public.fn_default_cash_account(),
    COALESCE(s.net_amount,0), COALESCE(s.sale_date,CURRENT_DATE),
    'Inventory Sale (Invoice: '||s.invoice_no||')',
    'cash', s.invoice_no,
    'inventory_sale', s.id::text, s.id::text, s.created_at
  FROM public.inventory_sales s
  WHERE s.status='completed'
    AND NOT EXISTS (
      SELECT 1 FROM public.finance_transactions ft
      WHERE ft.source_type='inventory_sale' AND ft.source_id=s.id::text
    );
  GET DIAGNOSTICS v_sale_count = ROW_COUNT;

  INSERT INTO public.finance_transactions (
    type, head_id, account_id, amount, date, description,
    payment_mode, reference, source_type, source_id, reference_id, created_at
  )
  SELECT 'expense',
    (SELECT id FROM public.expense_heads WHERE code='EXP-INV-PURCHASE' LIMIT 1),
    public.fn_default_cash_account(),
    COALESCE(p.total_amount,0), COALESCE(p.purchase_date,CURRENT_DATE),
    'Inventory Purchase (PO: '||p.purchase_no||')',
    'cash', p.purchase_no,
    'inventory_purchase', p.id::text, p.id::text, p.created_at
  FROM public.inventory_purchases p
  WHERE p.status='received'
    AND NOT EXISTS (
      SELECT 1 FROM public.finance_transactions ft
      WHERE ft.source_type='inventory_purchase' AND ft.source_id=p.id::text
    );
  GET DIAGNOSTICS v_purchase_count = ROW_COUNT;

  INSERT INTO public.finance_transactions (
    type, head_id, account_id, amount, date, description,
    payment_mode, reference, source_type, source_id, reference_id, created_at
  )
  SELECT 'expense',
    (SELECT id FROM public.expense_heads WHERE code='EXP-SALARY' LIMIT 1),
    public.fn_default_cash_account(),
    sp.amount, COALESCE(sp.payment_date,CURRENT_DATE),
    'Salary Payment ('||sp.month||' '||sp.year||')',
    COALESCE(sp.payment_method,'cash'), NULL,
    'salary_payment', sp.id::text, sp.id::text, sp.created_at
  FROM public.salary_payments sp
  WHERE NOT EXISTS (
    SELECT 1 FROM public.finance_transactions ft
    WHERE ft.source_type IN ('salary_payment','salary')
      AND (ft.source_id=sp.id::text OR ft.reference_id=sp.id::text)
  );
  GET DIAGNOSTICS v_salary_count = ROW_COUNT;

  -- Recalc all accounts
  FOR r IN SELECT id FROM public.financial_accounts WHERE is_active = true
  LOOP
    PERFORM public.fn_recalc_account_balance(r.id);
    v_acc_count := v_acc_count + 1;
  END LOOP;

  RETURN jsonb_build_object(
    'success', true,
    'fee_payments_synced',      v_fee_count,
    'inventory_sales_synced',   v_sale_count,
    'inventory_purchases_synced', v_purchase_count,
    'salary_payments_synced',   v_salary_count,
    'accounts_recalculated',    v_acc_count,
    'message', 'All finance sources synced to finance_transactions'
  );
END;
$$;


ALTER FUNCTION public.resync_all_finance_data() OWNER TO postgres;

--
-- Name: return_issuance_and_restore_stock(uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.return_issuance_and_restore_stock(p_issuance_id uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
  v_issuance RECORD;
  v_item_id UUID;
  v_quantity NUMERIC;
BEGIN
  -- ইস্যু ডিটেইলস পান
  SELECT * INTO v_issuance
  FROM public.inventory_issuances
  WHERE id = p_issuance_id;
  
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Issuance not found');
  END IF;
  
  -- যদি ইতিমধ্যে returned হয়ে থাকে
  IF v_issuance.status = 'returned' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Issuance already returned');
  END IF;
  
  v_item_id := v_issuance.item_id;
  v_quantity := v_issuance.quantity;
  
  -- স্টক বাড়ান
  UPDATE public.inventory_items
  SET current_stock = current_stock + v_quantity
  WHERE id = v_item_id;
  
  -- ইস্যু স্ট্যাটাস আপডেট করুন (updated_at বাদ দিয়ে)
  UPDATE public.inventory_issuances
  SET status = 'returned'
  WHERE id = p_issuance_id;
  
  RETURN jsonb_build_object(
    'success', true,
    'message', 'Item returned and stock restored',
    'stock_restored', v_quantity,
    'item_id', v_item_id
  );
  
EXCEPTION WHEN OTHERS THEN
  RETURN jsonb_build_object('success', false, 'error', SQLERRM);
END;
$$;


ALTER FUNCTION public.return_issuance_and_restore_stock(p_issuance_id uuid) OWNER TO postgres;

--
-- Name: reverse_payment(uuid, text, uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.reverse_payment(p_payment_id uuid, p_reason text, p_approved_by uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_payment RECORD;
    v_invoice RECORD;
    v_refund_id UUID;
BEGIN
    SELECT * INTO v_payment FROM public.fee_payments WHERE id = p_payment_id FOR UPDATE;
    IF NOT FOUND THEN
        RETURN JSONB_BUILD_OBJECT('success', false, 'error', 'Payment not found');
    END IF;
    
    SELECT * INTO v_invoice FROM public.fee_invoices WHERE id = v_payment.fee_transaction_id FOR UPDATE;
    
    INSERT INTO public.payment_refunds (payment_id, invoice_id, refund_amount, reason, status, approved_by, approved_at)
    VALUES (p_payment_id, v_payment.fee_transaction_id, v_payment.amount, p_reason, 'approved', p_approved_by, NOW())
    RETURNING id INTO v_refund_id;
    
    UPDATE public.fee_invoices
    SET paid_amount = paid_amount - v_payment.amount,
        due_amount = GREATEST(0, total - (paid_amount - v_payment.amount)),
        status = CASE 
            WHEN total - (paid_amount - v_payment.amount) <= 0 THEN 'paid'
            WHEN paid_amount - v_payment.amount > 0 THEN 'partial'
            ELSE 'pending'
        END,
        updated_at = NOW()
    WHERE id = v_payment.fee_transaction_id;
    
    RETURN JSONB_BUILD_OBJECT('success', true, 'refund_id', v_refund_id);
END;
$$;


ALTER FUNCTION public.reverse_payment(p_payment_id uuid, p_reason text, p_approved_by uuid) OWNER TO postgres;

--
-- Name: set_academic_year_dates(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.set_academic_year_dates() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_start_date DATE;
    v_end_date DATE;
BEGIN
    -- শিক্ষাবর্ষের শুরুর ও শেষের তারিখ বের করা
    SELECT start_date, end_date 
    INTO v_start_date, v_end_date
    FROM public.academic_years
    WHERE id = NEW.academic_year_id;
    
    -- যদি effective_from NULL হয় বা ভর্তি তারিখের চেয়ে বড় হয়, তাহলে শিক্ষাবর্ষের শুরুর তারিখ সেট করো
    IF NEW.effective_from IS NULL OR NEW.effective_from > v_start_date THEN
        NEW.effective_from := v_start_date;
    END IF;
    
    -- যদি effective_to NULL হয়, তাহলে শিক্ষাবর্ষের শেষ তারিখ সেট করো
    IF NEW.effective_to IS NULL THEN
        NEW.effective_to := v_end_date;
    END IF;
    
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.set_academic_year_dates() OWNER TO postgres;

--
-- Name: sync_attendance_on_leave_date_correction(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.sync_attendance_on_leave_date_correction() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    -- যদি ছুটির শেষ তারিখ ছোট/পরিবর্তন করা হয়, তবে পুরানো বাড়তি দিনের জন্য অ্যাটেনডেন্স লগ রিলিজ হবে
    IF (OLD.end_date IS DISTINCT FROM NEW.end_date AND NEW.status = 'Approved') THEN
        -- এখানে আপনার অ্যাটেনডেন্স লগ আপডেট করার লজিক ব্যাকএন্ড ট্রিগার হিসেবে কাজ করবে
        -- উদাহরণস্বরূপ: DELETE FROM public.student_attendance WHERE student_id = NEW.student_id AND date > NEW.end_date;
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.sync_attendance_on_leave_date_correction() OWNER TO postgres;

--
-- Name: sync_fee_payment_to_finance(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.sync_fee_payment_to_finance() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
  v_account_id       uuid;
  v_counter_acct_id  uuid;
  v_student_name     text;
BEGIN
  IF TG_OP = 'DELETE' THEN
    -- Clean up: delete voucher + journal entries by reference
    DELETE FROM public.vouchers
    WHERE reference_no = 'FEE-' || OLD.id::text;
    RETURN OLD;
  END IF;

  v_account_id := public.fn_default_cash_account();
  v_counter_acct_id := public.fn_system_account('Fee Income');

  SELECT name INTO v_student_name FROM public.students WHERE id = NEW.student_id;

  IF v_account_id IS NULL OR v_counter_acct_id IS NULL THEN
    RAISE WARNING 'sync_fee_payment: missing accounts for %', NEW.id;
    RETURN NEW;
  END IF;

  -- Delete previous voucher if this is an UPDATE
  DELETE FROM public.vouchers WHERE reference_no = 'FEE-' || NEW.id::text;

  PERFORM public.fn_create_double_entry(
    'receipt',
    COALESCE(NEW.payment_date::date, CURRENT_DATE),
    v_account_id,
    v_counter_acct_id,
    NEW.amount,
    true,
    COALESCE(v_student_name, 'Student'),
    'FEE-' || NEW.id::text,
    'Fee Payment',
    'Receipt ' || NEW.receipt_no
  );

  RETURN NEW;
EXCEPTION WHEN OTHERS THEN
  RAISE EXCEPTION 'Fee payment sync failed: %', SQLERRM;
END;
$$;


ALTER FUNCTION public.sync_fee_payment_to_finance() OWNER TO postgres;

--
-- Name: sync_inventory_purchase_to_finance(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.sync_inventory_purchase_to_finance() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
  v_account_id      uuid;
  v_counter_acct_id uuid;
  v_supplier_name   text;
BEGIN
  IF TG_OP = 'DELETE' THEN
    DELETE FROM public.vouchers WHERE reference_no = 'PUR-' || OLD.id::text;
    RETURN OLD;
  END IF;

  IF TG_OP = 'UPDATE' AND NEW.status = 'cancelled' THEN
    DELETE FROM public.vouchers WHERE reference_no = 'PUR-' || NEW.id::text;
    RETURN NEW;
  END IF;

  v_account_id := public.fn_default_cash_account();
  v_counter_acct_id := public.fn_system_account('Inventory Purchase Expense');

  SELECT company_name INTO v_supplier_name
  FROM public.inventory_suppliers WHERE id = NEW.supplier_id;

  IF v_account_id IS NULL OR v_counter_acct_id IS NULL THEN
    RAISE WARNING 'sync_inventory_purchase: missing accounts for %', NEW.id;
    RETURN NEW;
  END IF;

  DELETE FROM public.vouchers WHERE reference_no = 'PUR-' || NEW.id::text;

  PERFORM public.fn_create_double_entry(
    'payment',
    COALESCE(NEW.purchase_date, CURRENT_DATE),
    v_account_id,
    v_counter_acct_id,
    COALESCE(NEW.total_amount, 0),
    false,
    COALESCE(v_supplier_name, 'Supplier'),
    'PUR-' || NEW.id::text,
    'Inventory Purchase',
    'PO ' || NEW.purchase_no
  );

  RETURN NEW;
EXCEPTION WHEN OTHERS THEN
  RAISE EXCEPTION 'Inventory purchase sync failed: %', SQLERRM;
END;
$$;


ALTER FUNCTION public.sync_inventory_purchase_to_finance() OWNER TO postgres;

--
-- Name: sync_inventory_sale_to_finance(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.sync_inventory_sale_to_finance() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
  v_account_id      uuid;
  v_counter_acct_id uuid;
  v_student_name    text;
BEGIN
  IF TG_OP = 'DELETE' THEN
    DELETE FROM public.vouchers WHERE reference_no = 'SALE-' || OLD.id::text;
    RETURN OLD;
  END IF;

  -- If cancelled/returned, delete voucher
  IF TG_OP = 'UPDATE' AND NEW.status IN ('cancelled', 'returned') THEN
    DELETE FROM public.vouchers WHERE reference_no = 'SALE-' || NEW.id::text;
    RETURN NEW;
  END IF;

  v_account_id := public.fn_default_cash_account();
  v_counter_acct_id := public.fn_system_account('Inventory Sale Income');

  SELECT name INTO v_student_name FROM public.students WHERE id = NEW.student_id;

  IF v_account_id IS NULL OR v_counter_acct_id IS NULL THEN
    RAISE WARNING 'sync_inventory_sale: missing accounts for %', NEW.id;
    RETURN NEW;
  END IF;

  DELETE FROM public.vouchers WHERE reference_no = 'SALE-' || NEW.id::text;

  PERFORM public.fn_create_double_entry(
    'receipt',
    COALESCE(NEW.sale_date, CURRENT_DATE),
    v_account_id,
    v_counter_acct_id,
    COALESCE(NEW.net_amount, 0),
    true,
    COALESCE(v_student_name, 'Student'),
    'SALE-' || NEW.id::text,
    'Inventory Sale',
    'Invoice ' || NEW.invoice_no
  );

  RETURN NEW;
EXCEPTION WHEN OTHERS THEN
  RAISE EXCEPTION 'Inventory sale sync failed: %', SQLERRM;
END;
$$;


ALTER FUNCTION public.sync_inventory_sale_to_finance() OWNER TO postgres;

--
-- Name: sync_salary_expense_on_change(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.sync_salary_expense_on_change() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    IF (TG_OP = 'DELETE') THEN
        -- reference_id বা source_id যেকোনো একটি দিয়েই খুঁজুন
        DELETE FROM public.finance_transactions
        WHERE (reference_id = OLD.id::TEXT OR source_id = OLD.id::TEXT)
          AND source_type = 'salary_payment';
        RETURN OLD;
        
    ELSIF (TG_OP = 'UPDATE') THEN
        -- reference_id বা source_id যেকোনো একটি দিয়েই আপডেট করুন
        UPDATE public.finance_transactions
        SET 
            amount = NEW.amount,
            date = COALESCE(NEW.payment_date, CURRENT_DATE),
            payment_mode = COALESCE(NEW.payment_method, 'cash'),
            reference = NEW.reference_no,
            description = 'Salary Payment for Staff ID: ' || NEW.staff_id,
            updated_at = NOW()
        WHERE (reference_id = NEW.id::TEXT OR source_id = NEW.id::TEXT)
          AND source_type = 'salary_payment';
        RETURN NEW;
    END IF;
    
    RETURN NULL;
END;
$$;


ALTER FUNCTION public.sync_salary_expense_on_change() OWNER TO postgres;

--
-- Name: sync_salary_payment_to_finance(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.sync_salary_payment_to_finance() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
  v_account_id      uuid;
  v_counter_acct_id uuid;
  v_staff_name      text;
BEGIN
  IF TG_OP = 'DELETE' THEN
    DELETE FROM public.vouchers WHERE reference_no = 'SAL-' || OLD.id::text;
    RETURN OLD;
  END IF;

  v_account_id := public.fn_default_cash_account();
  v_counter_acct_id := public.fn_system_account('Salary Expense');

  SELECT name INTO v_staff_name FROM public.staff WHERE id = NEW.staff_id;

  IF v_account_id IS NULL OR v_counter_acct_id IS NULL THEN
    RAISE WARNING 'sync_salary_payment: missing accounts for %', NEW.id;
    RETURN NEW;
  END IF;

  DELETE FROM public.vouchers WHERE reference_no = 'SAL-' || NEW.id::text;

  PERFORM public.fn_create_double_entry(
    'payment',
    COALESCE(NEW.payment_date, CURRENT_DATE),
    v_account_id,
    v_counter_acct_id,
    NEW.amount,
    false,
    COALESCE(v_staff_name, 'Staff'),
    'SAL-' || NEW.id::text,
    'Salary Payment',
    'Salary ' || NEW.month || ' ' || NEW.year::text   -- ✅ FIX: ::text cast
  );

  RETURN NEW;
EXCEPTION WHEN OTHERS THEN
  RAISE EXCEPTION 'Salary payment sync failed: %', SQLERRM;
END;
$$;


ALTER FUNCTION public.sync_salary_payment_to_finance() OWNER TO postgres;

--
-- Name: sync_students_on_fee_structure_change(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.sync_students_on_fee_structure_change() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_student RECORD;
BEGIN
    IF NEW.is_active = true THEN
        FOR v_student IN 
            SELECT id FROM public.students 
            WHERE academic_year_id = NEW.academic_year_id 
              AND class_id = NEW.class_id 
              AND status = 'active'
        LOOP
            PERFORM public.fn_auto_assign_fee_structure(v_student.id, NEW.academic_year_id);
        END LOOP;
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.sync_students_on_fee_structure_change() OWNER TO postgres;

--
-- Name: sync_voucher_to_finance(uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.sync_voucher_to_finance(p_voucher_id uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
DECLARE
  v_voucher RECORD;
  v_entry RECORD;
  v_account RECORD;
  v_synced int := 0;
  v_skipped int := 0;
  v_net_effect numeric;
  v_tx_type varchar(20);
  v_tx_amount numeric;
BEGIN
  -- ─── Load voucher ─────────────────────────────────────────
  SELECT * INTO v_voucher 
  FROM public.vouchers 
  WHERE id = p_voucher_id;
  
  IF v_voucher IS NULL THEN
    RETURN jsonb_build_object(
      'success', false, 
      'error', 'Voucher not found: ' || p_voucher_id
    );
  END IF;
  
  -- ─── Delete previous mirror entries (if re-syncing) ────────
  DELETE FROM public.finance_transactions
  WHERE source_type = 'voucher' 
    AND source_id = p_voucher_id::text;
  
  -- ─── Loop through journal entries ─────────────────────────
  FOR v_entry IN
    SELECT * 
    FROM public.journal_entries 
    WHERE voucher_id = p_voucher_id
      AND account_id IS NOT NULL
  LOOP
    -- Load account from financial_accounts
    SELECT * INTO v_account
    FROM public.financial_accounts
    WHERE id = v_entry.account_id;
    
    -- Skip if not a financial_account (e.g., old chart_of_accounts id)
    IF v_account IS NULL THEN
      v_skipped := v_skipped + 1;
      CONTINUE;
    END IF;
    
    -- Skip Cash / Bank / Mobile Bank — already handled by 
    -- fee_payment / salary / inventory triggers
    IF v_account.type IN ('cash', 'bank', 'mobile_bank') 
       AND v_account.account_category = 'asset' THEN
      v_skipped := v_skipped + 1;
      CONTINUE;
    END IF;
    
    -- ─── Determine net effect ────────────────────────────────
    -- For assets (fixed_asset, current_asset): 
    --     Debit increases asset → but that's not income/expense
    --     So we skip pure-asset accounts to avoid double-counting
    -- 
    -- For liability / equity: 
    --     Credit increases liability/equity
    --     We record this as "income" (mirror) so balance sheet shows it
    --
    -- For expense-type: 
    --     Debit increases expense → record as "expense"
    --
    -- Actual logic: We look at the debit/credit to infer the effect:
    --   - If Debit > Credit and account is expense → expense
    --   - If Credit > Debit and account is liability/equity/revenue → income
    --   - For fixed_asset: debit increases asset → we need a mirror entry
    --     We record as 'expense' (asset purchase consumes resource)
    --   - For drawing: debit increases drawing → we record as 'expense'
    
    v_net_effect := COALESCE(v_entry.debit, 0) - COALESCE(v_entry.credit, 0);
    
    IF v_net_effect = 0 THEN
      v_skipped := v_skipped + 1;
      CONTINUE;
    END IF;
    
    -- Categorize based on account_category
    IF v_account.account_category IN ('fixed_asset', 'current_asset', 'asset') THEN
      -- Asset increase (debit) → money spent → 'expense'
      -- Asset decrease (credit) → money received → 'income'
      IF v_net_effect > 0 THEN
        v_tx_type := 'expense';
        v_tx_amount := v_net_effect;
      ELSE
        v_tx_type := 'income';
        v_tx_amount := ABS(v_net_effect);
      END IF;
      
    ELSIF v_account.account_category IN ('liability', 'loan', 'payable') THEN
      -- Liability increase (credit) → money received → 'income'
      -- Liability decrease (debit) → money paid → 'expense'
      IF v_net_effect < 0 THEN
        v_tx_type := 'income';
        v_tx_amount := ABS(v_net_effect);
      ELSE
        v_tx_type := 'expense';
        v_tx_amount := v_net_effect;
      END IF;
      
    ELSIF v_account.account_category IN ('equity', 'capital') THEN
      -- Equity/Capital increase (credit) → 'income'
      -- Equity decrease (debit) → 'expense'
      IF v_net_effect < 0 THEN
        v_tx_type := 'income';
        v_tx_amount := ABS(v_net_effect);
      ELSE
        v_tx_type := 'expense';
        v_tx_amount := v_net_effect;
      END IF;
      
    ELSIF v_account.account_category = 'drawing' THEN
      -- Drawings increase (debit) → 'expense'
      IF v_net_effect > 0 THEN
        v_tx_type := 'expense';
        v_tx_amount := v_net_effect;
      ELSE
        v_tx_type := 'income';
        v_tx_amount := ABS(v_net_effect);
      END IF;
      
    ELSE
      -- Fallback: debit = expense, credit = income
      IF v_net_effect > 0 THEN
        v_tx_type := 'expense';
        v_tx_amount := v_net_effect;
      ELSE
        v_tx_type := 'income';
        v_tx_amount := ABS(v_net_effect);
      END IF;
    END IF;
    
    -- ─── Insert mirror entry ─────────────────────────────────
    INSERT INTO public.finance_transactions (
      type,
      account_id,
      amount,
      date,
      description,
      reference,
      source_type,
      source_id,
      reference_id,
      created_at
    ) VALUES (
      v_tx_type,
      v_account.id,
      v_tx_amount,
      v_voucher.voucher_date,
      COALESCE(v_voucher.narration, '') || 
        CASE WHEN v_entry.description IS NOT NULL 
             THEN ' - ' || v_entry.description 
             ELSE '' END,
      v_voucher.voucher_no,
      'voucher',
      p_voucher_id::text,
      p_voucher_id::text,
      NOW()
    );
    
    v_synced := v_synced + 1;
  END LOOP;
  
  RETURN jsonb_build_object(
    'success', true,
    'voucher_id', p_voucher_id,
    'voucher_no', v_voucher.voucher_no,
    'synced_entries', v_synced,
    'skipped_entries', v_skipped,
    'message', 'Voucher synced to finance_transactions'
  );
  
EXCEPTION WHEN OTHERS THEN
  RETURN jsonb_build_object(
    'success', false,
    'error', SQLERRM,
    'voucher_id', p_voucher_id
  );
END;
$$;


ALTER FUNCTION public.sync_voucher_to_finance(p_voucher_id uuid) OWNER TO postgres;

--
-- Name: FUNCTION sync_voucher_to_finance(p_voucher_id uuid); Type: COMMENT; Schema: public; Owner: postgres
--

COMMENT ON FUNCTION public.sync_voucher_to_finance(p_voucher_id uuid) IS 'Sync a voucher''s journal entries to finance_transactions for Balance Sheet integration';


--
-- Name: tg_landing_settings_updated_at(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.tg_landing_settings_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  NEW.updated_at := NOW();
  RETURN NEW;
END;
$$;


ALTER FUNCTION public.tg_landing_settings_updated_at() OWNER TO postgres;

--
-- Name: trg_auto_assign_on_new_student(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.trg_auto_assign_on_new_student() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    PERFORM public.fn_auto_assign_fee_structure(NEW.id);
    RETURN NEW;
EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'Auto fee assignment failed for student %: %', NEW.id, SQLERRM;
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.trg_auto_assign_on_new_student() OWNER TO postgres;

--
-- Name: trg_auto_reassign_on_assignment_delete(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.trg_auto_reassign_on_assignment_delete() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_academic_year_id uuid;
    v_structure_id uuid;
    v_class_id uuid;
    v_student_status text;
    v_new_assignment_id uuid;
BEGIN
    SELECT class_id, status 
    INTO v_class_id, v_student_status
    FROM public.students
    WHERE id = OLD.student_id;
    
    IF v_class_id IS NULL OR v_student_status != 'active' THEN
        RETURN OLD;
    END IF;
    
    v_academic_year_id := COALESCE(
        OLD.academic_year_id,
        (SELECT id FROM public.academic_years WHERE is_current = true LIMIT 1)
    );
    
    IF v_academic_year_id IS NULL THEN
        RETURN OLD;
    END IF;
    
    SELECT id INTO v_structure_id
    FROM public.fee_structures
    WHERE class_id = v_class_id
      AND academic_year_id = v_academic_year_id
      AND is_active = true
    LIMIT 1;
    
    IF v_structure_id IS NULL THEN
        RETURN OLD;
    END IF;
    
    IF EXISTS (
        SELECT 1 FROM public.fee_student_assignments
        WHERE student_id = OLD.student_id
          AND academic_year_id = v_academic_year_id
          AND is_active = true
    ) THEN
        RETURN OLD;
    END IF;
    
    v_new_assignment_id := public.fn_auto_assign_fee_structure(
        OLD.student_id,
        v_academic_year_id
    );
    
    IF v_new_assignment_id IS NOT NULL THEN
        BEGIN
            PERFORM public.generate_dues_from_structure(
                OLD.student_id,
                v_academic_year_id,
                TO_CHAR(NOW(), 'YYYY-MM')
            );
        EXCEPTION WHEN OTHERS THEN
            RAISE WARNING 'Dues generation failed for %: %', OLD.student_id, SQLERRM;
        END;
    END IF;
    
    RETURN OLD;
    
EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'Auto-reassign failed for %: %', OLD.student_id, SQLERRM;
    RETURN OLD;
END;
$$;


ALTER FUNCTION public.trg_auto_reassign_on_assignment_delete() OWNER TO postgres;

--
-- Name: trg_auto_reassign_on_class_change(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.trg_auto_reassign_on_class_change() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    IF (OLD.class_id IS DISTINCT FROM NEW.class_id) THEN
        UPDATE public.fee_student_assignments
        SET is_active = false,
            effective_to = CURRENT_DATE,
            updated_at = NOW()
        WHERE student_id = NEW.id
          AND is_active = true;

        PERFORM public.fn_auto_assign_fee_structure(NEW.id);
    END IF;
    RETURN NEW;
EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'Auto re-assignment failed for student %: %', NEW.id, SQLERRM;
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.trg_auto_reassign_on_class_change() OWNER TO postgres;

--
-- Name: trg_recalc_account_balance(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.trg_recalc_account_balance() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    PERFORM public.fn_recalc_account_balance(OLD.account_id);
    RETURN OLD;
  ELSIF TG_OP = 'UPDATE' THEN
    -- If account_id changed, recalc BOTH old and new
    IF OLD.account_id IS DISTINCT FROM NEW.account_id THEN
      PERFORM public.fn_recalc_account_balance(OLD.account_id);
    END IF;
    PERFORM public.fn_recalc_account_balance(NEW.account_id);
    RETURN NEW;
  ELSE
    PERFORM public.fn_recalc_account_balance(NEW.account_id);
    RETURN NEW;
  END IF;
END;
$$;


ALTER FUNCTION public.trg_recalc_account_balance() OWNER TO postgres;

--
-- Name: trg_recalc_from_journal(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.trg_recalc_from_journal() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
  v_account_category text;
BEGIN
  IF TG_OP = 'DELETE' THEN
    UPDATE public.financial_accounts fa
    SET current_balance = COALESCE((
      SELECT SUM(
        CASE
          WHEN fa.account_category IN ('asset','current_asset','fixed_asset','expense','drawing')
            THEN COALESCE(je.debit, 0) - COALESCE(je.credit, 0)
          ELSE COALESCE(je.credit, 0) - COALESCE(je.debit, 0)
        END
      )
      FROM public.journal_entries je
      WHERE je.account_id = fa.id
    ), 0),
    updated_at = NOW()
    WHERE fa.id = OLD.account_id;
    RETURN OLD;
  END IF;

  -- INSERT or UPDATE: recalc for NEW account_id
  UPDATE public.financial_accounts fa
  SET current_balance = COALESCE((
    SELECT SUM(
      CASE
        WHEN fa.account_category IN ('asset','current_asset','fixed_asset','expense','drawing')
          THEN COALESCE(je.debit, 0) - COALESCE(je.credit, 0)
        ELSE COALESCE(je.credit, 0) - COALESCE(je.debit, 0)
      END
    )
    FROM public.journal_entries je
    WHERE je.account_id = fa.id
  ), 0),
  updated_at = NOW()
  WHERE fa.id = NEW.account_id;

  -- If account_id changed, also recalc old
  IF TG_OP = 'UPDATE' AND OLD.account_id IS DISTINCT FROM NEW.account_id THEN
    UPDATE public.financial_accounts fa
    SET current_balance = COALESCE((
      SELECT SUM(
        CASE
          WHEN fa.account_category IN ('asset','current_asset','fixed_asset','expense','drawing')
            THEN COALESCE(je.debit, 0) - COALESCE(je.credit, 0)
          ELSE COALESCE(je.credit, 0) - COALESCE(je.debit, 0)
        END
      )
      FROM public.journal_entries je
      WHERE je.account_id = fa.id
    ), 0),
    updated_at = NOW()
    WHERE fa.id = OLD.account_id;
  END IF;

  RETURN NEW;
END;
$$;


ALTER FUNCTION public.trg_recalc_from_journal() OWNER TO postgres;

--
-- Name: trg_sync_enrollment_on_admission(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.trg_sync_enrollment_on_admission() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    IF NEW.academic_year_id IS NOT NULL AND NEW.class_id IS NOT NULL THEN
        INSERT INTO public.student_enrollments (
            student_id, academic_year_id, class_id, section_id, 
            roll_no, enrollment_status, enrolled_on
        )
        VALUES (
            NEW.id, NEW.academic_year_id, NEW.class_id, NEW.section_id,
            NEW.class_roll, 'active', COALESCE(NEW.admission_date, CURRENT_DATE)
        )
        ON CONFLICT (student_id, academic_year_id) DO NOTHING;
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.trg_sync_enrollment_on_admission() OWNER TO postgres;

--
-- Name: trg_sync_enrollment_on_class_change(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.trg_sync_enrollment_on_class_change() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    IF (OLD.class_id IS DISTINCT FROM NEW.class_id)
       OR (OLD.section_id IS DISTINCT FROM NEW.section_id)
       OR (OLD.academic_year_id IS DISTINCT FROM NEW.academic_year_id) THEN
        IF NEW.academic_year_id IS NOT NULL AND NEW.class_id IS NOT NULL THEN
            UPDATE public.student_enrollments
            SET class_id = NEW.class_id, 
                section_id = NEW.section_id,
                roll_no = NEW.class_roll, 
                updated_at = NOW()
            WHERE student_id = NEW.id 
              AND academic_year_id = NEW.academic_year_id;
            
            IF NOT FOUND THEN
                INSERT INTO public.student_enrollments (
                    student_id, academic_year_id, class_id, section_id,
                    roll_no, enrollment_status, enrolled_on
                )
                VALUES (
                    NEW.id, NEW.academic_year_id, NEW.class_id, NEW.section_id,
                    NEW.class_roll, 'active', COALESCE(NEW.admission_date, CURRENT_DATE)
                )
                ON CONFLICT (student_id, academic_year_id) DO NOTHING;
            END IF;
        END IF;
    END IF;
    RETURN NEW;
EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'Enrollment sync failed for student %: %', NEW.id, SQLERRM;
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.trg_sync_enrollment_on_class_change() OWNER TO postgres;

--
-- Name: trigger_process_fee_payment(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.trigger_process_fee_payment() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    -- Trigger function reads NEW.allocations inside process_fee_payment
    PERFORM public.process_fee_payment(NEW.id);
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.trigger_process_fee_payment() OWNER TO postgres;

--
-- Name: trigger_update_payment_allocations(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.trigger_update_payment_allocations() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    -- Skip nested triggers
    IF pg_trigger_depth() > 1 THEN
        RETURN NEW;
    END IF;
    
    -- 🔴 ADD THIS: Skip if only paid_amount changed (STEP 4 UPDATE)
    -- Only reprocess if user actually edited amount/discount/fine/payment_date
    IF (OLD.amount IS DISTINCT FROM NEW.amount) OR
       (OLD.discount_amount IS DISTINCT FROM NEW.discount_amount) OR
       (OLD.fine_amount IS DISTINCT FROM NEW.fine_amount) OR
       (OLD.payment_date IS DISTINCT FROM NEW.payment_date) THEN
        
        -- 🔴 Only reprocess if paid_amount is NOT changing from 0 to amount
        -- (i.e., only if user manually edited the payment, not trigger processing)
        IF OLD.paid_amount IS DISTINCT FROM NEW.paid_amount 
           AND OLD.amount IS NOT DISTINCT FROM NEW.amount
           AND OLD.discount_amount IS NOT DISTINCT FROM NEW.discount_amount
           AND OLD.fine_amount IS NOT DISTINCT FROM NEW.fine_amount
           AND OLD.payment_date IS NOT DISTINCT FROM NEW.payment_date THEN
            -- paid_amount changed but nothing else → skip (likely internal)
            RETURN NEW;
        END IF;
        
        DELETE FROM public.payment_allocations WHERE payment_id = NEW.id;
        DELETE FROM public.fee_transactions WHERE receipt_no = NEW.receipt_no;
        
        PERFORM public.process_fee_payment(NEW.id);
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.trigger_update_payment_allocations() OWNER TO postgres;

--
-- Name: update_certificate_templates_updated_at(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.update_certificate_templates_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    NEW.updated_at = NOW();
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.update_certificate_templates_updated_at() OWNER TO postgres;

--
-- Name: update_daily_due_status(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.update_daily_due_status() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_due RECORD;
    v_fine_amount NUMERIC;
    v_today DATE := CURRENT_DATE;
    v_updated_count INT := 0;
BEGIN
    -- Update overdue status and calculate fines
    FOR v_due IN
        SELECT *
        FROM public.student_fee_dues
        WHERE status IN ('pending', 'partial')
            AND due_date < v_today
            AND due_amount > 0.01
    LOOP
        -- Calculate fine
        v_fine_amount := public.calculate_late_fine(
            v_due.student_id,
            v_due.category_id,
            v_due.month,
            v_due.due_date,
            v_due.due_amount
        );
        
        -- Update due record
        UPDATE public.student_fee_dues
        SET 
            status = 'overdue',
            fine_amount = v_fine_amount,
            updated_at = NOW()
        WHERE id = v_due.id
            AND status IN ('pending', 'partial')
            AND due_amount > 0.01;
            
        v_updated_count := v_updated_count + 1;
    END LOOP;
    
    -- Log the update (optional)
    IF v_updated_count > 0 THEN
        RAISE NOTICE 'Updated % overdue dues with fines', v_updated_count;
    END IF;
END;
$$;


ALTER FUNCTION public.update_daily_due_status() OWNER TO postgres;

--
-- Name: update_exam_settings_updated_at(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.update_exam_settings_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    NEW.updated_at = NOW();
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.update_exam_settings_updated_at() OWNER TO postgres;

--
-- Name: update_fee_assignment_updated_at(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.update_fee_assignment_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    NEW.updated_at = NOW();
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.update_fee_assignment_updated_at() OWNER TO postgres;

--
-- Name: update_fines_for_overdue(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.update_fines_for_overdue() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_updated INT := 0;
    v_due RECORD;
    v_fine_amount NUMERIC;
BEGIN
    FOR v_due IN
        SELECT *
        FROM public.student_fee_dues
        WHERE status = 'overdue'
            AND due_amount > 0
            AND fine_amount = 0
    LOOP
        v_fine_amount := public.calculate_late_fine(
            v_due.student_id,
            v_due.category_id,
            v_due.month,
            v_due.due_date,
            v_due.due_amount
        );
        
        IF v_fine_amount > 0 THEN
            UPDATE public.student_fee_dues
            SET fine_amount = v_fine_amount,
                updated_at = NOW()
            WHERE id = v_due.id;
            
            v_updated := v_updated + 1;
        END IF;
    END LOOP;
    
    RETURN jsonb_build_object(
        'updated_count', v_updated,
        'message', 'Fines updated successfully'
    );
END;
$$;


ALTER FUNCTION public.update_fines_for_overdue() OWNER TO postgres;

--
-- Name: update_leave_balance_on_approval(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.update_leave_balance_on_approval() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    leave_days INTEGER;
BEGIN
    IF NEW.status = 'approved' AND (OLD.status != 'approved' OR OLD.status IS NULL) THEN
        leave_days := (NEW.end_date - NEW.start_date) + 1;
        
        UPDATE public.leave_balances
        SET 
            used_days = used_days + leave_days,
            remaining_days = total_days - (used_days + leave_days),
            updated_at = NOW()
        WHERE staff_id = NEW.staff_id AND category_name = NEW.type;
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.update_leave_balance_on_approval() OWNER TO postgres;

--
-- Name: update_salary_balance_on_payment(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.update_salary_balance_on_payment() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    v_net_salary NUMERIC := 0;
    v_total_paid NUMERIC := 0;
    v_due NUMERIC := 0;
    v_signed_balance NUMERIC := 0;
    v_status TEXT := 'unpaid';
    v_month_int INT;
    v_staff_id UUID;
    v_payment_month TEXT;
    v_payment_year INT;
    v_is_blocked boolean := false;
    v_block_reason text;
    v_due_date date;
BEGIN
    IF TG_OP = 'DELETE' THEN
        v_staff_id := OLD.staff_id;
        v_payment_month := OLD.month;
        v_payment_year := OLD.year;
    ELSE
        v_staff_id := NEW.staff_id;
        v_payment_month := NEW.month;
        v_payment_year := NEW.year;
    END IF;

    v_month_int := CASE 
        WHEN v_payment_month ILIKE 'January'   THEN 1
        WHEN v_payment_month ILIKE 'February'  THEN 2
        WHEN v_payment_month ILIKE 'March'     THEN 3
        WHEN v_payment_month ILIKE 'April'     THEN 4
        WHEN v_payment_month ILIKE 'May'       THEN 5
        WHEN v_payment_month ILIKE 'June'      THEN 6
        WHEN v_payment_month ILIKE 'July'      THEN 7
        WHEN v_payment_month ILIKE 'August'    THEN 8
        WHEN v_payment_month ILIKE 'September' THEN 9
        WHEN v_payment_month ILIKE 'October'   THEN 10
        WHEN v_payment_month ILIKE 'November'  THEN 11
        WHEN v_payment_month ILIKE 'December'  THEN 12
        ELSE v_payment_month::INT
    END;

    IF TG_OP != 'DELETE' THEN
        SELECT net_salary, is_blocked, block_reason
        INTO v_net_salary, v_is_blocked, v_block_reason
        FROM public.calculate_staff_salary(v_staff_id, v_month_int, v_payment_year);

        IF v_is_blocked THEN
            RAISE EXCEPTION 'Cannot pay salary for % % — %', 
                v_payment_month, v_payment_year, 
                COALESCE(v_block_reason, 'outside employment period');
        END IF;
    END IF;

    v_due_date := (make_date(v_payment_year, v_month_int, 1) + INTERVAL '1 month')::date;

    SELECT COALESCE(SUM(amount), 0) INTO v_total_paid
    FROM public.salary_payments
    WHERE staff_id = v_staff_id 
      AND month = v_payment_month
      AND year = v_payment_year;

    IF v_net_salary = 0 THEN
        v_net_salary := v_total_paid;
    END IF;

    -- ✅ CHANGED: keep SIGNED balance (negative = advance)
    v_signed_balance := v_net_salary - v_total_paid;
    v_due := GREATEST(0, v_signed_balance);

    IF v_signed_balance <= 0 AND v_total_paid > 0 THEN
        v_status := 'paid';
    ELSIF v_total_paid > 0 THEN
        v_status := 'partial';
    ELSE
        v_status := 'unpaid';
    END IF;

    INSERT INTO public.salary_balances (
        staff_id, month, year, expected_salary, paid_amount, 
        due_amount, balance, status, due_date, updated_at
    )
    VALUES (
        v_staff_id, v_payment_month, v_payment_year, v_net_salary,
        v_total_paid, v_due, v_signed_balance,
        v_status, v_due_date, NOW()
    )
    ON CONFLICT (staff_id, month, year) DO UPDATE SET
        expected_salary = EXCLUDED.expected_salary,
        paid_amount = EXCLUDED.paid_amount,
        due_amount = EXCLUDED.due_amount,
        balance = EXCLUDED.balance,
        status = EXCLUDED.status,
        due_date = EXCLUDED.due_date,
        updated_at = NOW();

    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Salary balance update failed: %', SQLERRM;
END;
$$;


ALTER FUNCTION public.update_salary_balance_on_payment() OWNER TO postgres;

--
-- Name: update_staff_on_promotion(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.update_staff_on_promotion() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    UPDATE public.staff
    SET 
        designation = NEW.new_designation,
        salary_category_id = NEW.new_salary_category_id,
        updated_at = NOW()
    WHERE id = NEW.staff_id;
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.update_staff_on_promotion() OWNER TO postgres;

--
-- Name: update_staff_status_on_leave(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.update_staff_status_on_leave() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    -- যখন লিভ Approved হবে
    IF NEW.status = 'approved' AND (OLD.status != 'approved' OR OLD.status IS NULL) THEN
        -- স্টাফের স্ট্যাটাস 'on_leave' এ আপডেট করুন
        UPDATE public.staff
        SET 
            status = 'on_leave',
            updated_at = NOW()
        WHERE id = NEW.staff_id;
    
    -- যখন লিভ Rejected হবে বা Expired হবে
    ELSIF NEW.status = 'rejected' OR NEW.status = 'expired' THEN
        -- চেক করুন স্টাফের অন্য কোন Approved লিভ আছে কিনা
        IF NOT EXISTS (
            SELECT 1 FROM public.leaves 
            WHERE staff_id = NEW.staff_id 
            AND status = 'approved' 
            AND id != NEW.id
            AND start_date <= CURRENT_DATE
            AND end_date >= CURRENT_DATE
        ) THEN
            -- যদি না থাকে, স্ট্যাটাস 'active' এ ফেরান
            UPDATE public.staff
            SET 
                status = 'active',
                updated_at = NOW()
            WHERE id = NEW.staff_id;
        END IF;
    END IF;
    
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.update_staff_status_on_leave() OWNER TO postgres;

--
-- Name: update_updated_at_column(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.update_updated_at_column() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    NEW.updated_at = NOW();
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.update_updated_at_column() OWNER TO postgres;

--
-- Name: validate_mark_status_transition(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.validate_mark_status_transition() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    -- Once locked, cannot change ANY field
    IF OLD.entry_status = 'locked' THEN
        RAISE EXCEPTION 'Cannot modify locked marks. Status: %, ID: %', OLD.entry_status, OLD.id;
    END IF;
    
    -- Draft → only submitted allowed
    IF OLD.entry_status = 'draft' AND NEW.entry_status NOT IN ('submitted', 'draft') THEN
        RAISE EXCEPTION 'Invalid transition: draft can only go to submitted. Current: %, New: %', 
            OLD.entry_status, NEW.entry_status;
    END IF;
    
    -- Submitted → only verified allowed
    IF OLD.entry_status = 'submitted' AND NEW.entry_status NOT IN ('verified', 'submitted') THEN
        RAISE EXCEPTION 'Invalid transition: submitted can only go to verified. Current: %, New: %', 
            OLD.entry_status, NEW.entry_status;
    END IF;
    
    -- Verified → only locked allowed
    IF OLD.entry_status = 'verified' AND NEW.entry_status NOT IN ('locked', 'verified') THEN
        RAISE EXCEPTION 'Invalid transition: verified can only go to locked. Current: %, New: %', 
            OLD.entry_status, NEW.entry_status;
    END IF;
    
    -- Log status change (audit) - only if audit_logs table exists
    -- (Skip if table doesn't exist yet)
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.validate_mark_status_transition() OWNER TO postgres;

SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: academic_years; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.academic_years (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    year_name character varying(50) NOT NULL,
    name character varying(100),
    start_date date,
    end_date date,
    is_active boolean DEFAULT true,
    is_current boolean DEFAULT false,
    created_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.academic_years OWNER TO postgres;

--
-- Name: account_credentials; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.account_credentials (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid,
    email text NOT NULL,
    password text NOT NULL,
    full_name text,
    role text,
    entity_type text,
    entity_id uuid,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    is_downloaded boolean DEFAULT false,
    last_downloaded_at timestamp with time zone,
    download_count integer DEFAULT 0
);


ALTER TABLE public.account_credentials OWNER TO postgres;

--
-- Name: staff; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.staff (
    id uuid DEFAULT extensions.uuid_generate_v4() NOT NULL,
    organization_id uuid,
    user_id uuid,
    employee_id character varying(50),
    name character varying(255) NOT NULL,
    name_bn character varying(255),
    designation character varying(100),
    qualification character varying(255),
    experience integer,
    dob date,
    gender character varying(20),
    nid_no character varying(50),
    blood_group character varying(10),
    address text,
    contact character varying(20),
    email character varying(100),
    photo_url text,
    salary_category_id uuid,
    salary numeric(10,2),
    role character varying(50) DEFAULT 'teacher'::character varying,
    status character varying(20) DEFAULT 'active'::character varying,
    joining_date date,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    resign_date date,
    resign_reason text,
    father_name character varying(255),
    mother_name character varying(255),
    village character varying(255),
    post_office character varying(255),
    police_station character varying(255),
    district character varying(100),
    bank_name character varying(255),
    account_number character varying(50),
    phone character varying(20),
    emergency_contact character varying(20),
    remarks text,
    CONSTRAINT staff_status_check CHECK (((status)::text = ANY ((ARRAY['active'::character varying, 'inactive'::character varying, 'on_leave'::character varying, 'resigned'::character varying, 'terminated'::character varying])::text[])))
);


ALTER TABLE public.staff OWNER TO postgres;

--
-- Name: active_staff; Type: VIEW; Schema: public; Owner: postgres
--

CREATE VIEW public.active_staff AS
 SELECT id,
    organization_id,
    user_id,
    employee_id,
    name,
    name_bn,
    designation,
    qualification,
    experience,
    dob,
    gender,
    nid_no,
    blood_group,
    address,
    contact,
    email,
    photo_url,
    salary_category_id,
    salary,
    role,
    status,
    joining_date,
    created_at,
    updated_at,
    resign_date,
    resign_reason,
    father_name,
    mother_name,
    village,
    post_office,
    police_station,
    district,
    bank_name,
    account_number,
    phone,
    emergency_contact,
    remarks
   FROM public.staff
  WHERE ((status)::text <> 'resigned'::text);


ALTER VIEW public.active_staff OWNER TO postgres;

--
-- Name: address_districts; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.address_districts (
    id uuid DEFAULT extensions.uuid_generate_v4() NOT NULL,
    name character varying(255) NOT NULL,
    created_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.address_districts OWNER TO postgres;

--
-- Name: address_police_stations; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.address_police_stations (
    id uuid DEFAULT extensions.uuid_generate_v4() NOT NULL,
    name character varying(255) NOT NULL,
    created_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.address_police_stations OWNER TO postgres;

--
-- Name: address_post_offices; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.address_post_offices (
    id uuid DEFAULT extensions.uuid_generate_v4() NOT NULL,
    name character varying(255) NOT NULL,
    created_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.address_post_offices OWNER TO postgres;

--
-- Name: address_villages; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.address_villages (
    id uuid DEFAULT extensions.uuid_generate_v4() NOT NULL,
    name character varying(255) NOT NULL,
    created_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.address_villages OWNER TO postgres;

--
-- Name: advance_installments; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.advance_installments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    advance_id uuid,
    month text NOT NULL,
    year integer NOT NULL,
    amount numeric(10,2) NOT NULL,
    status text DEFAULT 'pending'::text,
    paid_at timestamp without time zone,
    created_at timestamp without time zone DEFAULT now()
);


ALTER TABLE public.advance_installments OWNER TO postgres;

--
-- Name: advance_payments; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.advance_payments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    student_id uuid NOT NULL,
    amount numeric(12,2) NOT NULL,
    remaining_balance numeric(12,2) NOT NULL,
    created_at timestamp without time zone DEFAULT now(),
    updated_at timestamp without time zone DEFAULT now()
);


ALTER TABLE public.advance_payments OWNER TO postgres;

--
-- Name: attendance_holidays; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.attendance_holidays (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    title text NOT NULL,
    holiday_date date NOT NULL,
    type text,
    description text,
    created_at timestamp with time zone DEFAULT now(),
    is_optional boolean DEFAULT false
);


ALTER TABLE public.attendance_holidays OWNER TO postgres;

--
-- Name: attendance_settings; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.attendance_settings (
    id text DEFAULT 'general_settings'::text NOT NULL,
    is_friday_off boolean DEFAULT true,
    is_saturday_off boolean DEFAULT false,
    updated_at timestamp with time zone DEFAULT now(),
    school_start_time time without time zone DEFAULT '08:00:00'::time without time zone,
    late_after time without time zone DEFAULT '08:15:00'::time without time zone,
    half_day_after time without time zone DEFAULT '11:00:00'::time without time zone,
    school_end_time time without time zone DEFAULT '14:00:00'::time without time zone,
    sms_notification_enabled boolean DEFAULT true
);


ALTER TABLE public.attendance_settings OWNER TO postgres;

--
-- Name: audit_logs; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.audit_logs (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    entity_type character varying(100) NOT NULL,
    entity_id uuid NOT NULL,
    action character varying(50) NOT NULL,
    old_data jsonb,
    new_data jsonb,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.audit_logs OWNER TO postgres;

--
-- Name: certificate_templates; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.certificate_templates (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name character varying(100) NOT NULL,
    template_type character varying(50),
    header_html text,
    body_html text,
    footer_html text,
    signature_settings jsonb DEFAULT '{"date": true, "teacher_signature": true, "principal_signature": true}'::jsonb,
    is_active boolean DEFAULT true,
    created_at timestamp without time zone DEFAULT now(),
    paper_size character varying(20) DEFAULT 'A4'::character varying,
    orientation character varying(20) DEFAULT 'landscape'::character varying,
    font_title character varying(100) DEFAULT 'Cinzel'::character varying,
    font_body character varying(100) DEFAULT 'Inter'::character varying,
    font_signature character varying(100) DEFAULT 'Alex Brush'::character varying,
    font_size character varying(20) DEFAULT '16px'::character varying,
    line_height character varying(20) DEFAULT '1.6'::character varying,
    text_align character varying(20) DEFAULT 'center'::character varying,
    border_style character varying(50) DEFAULT 'golden'::character varying,
    border_width character varying(20) DEFAULT '12px'::character varying,
    border_color character varying(20) DEFAULT '#d4af37'::character varying,
    background_color character varying(20) DEFAULT '#ffffff'::character varying,
    watermark_type character varying(20) DEFAULT 'text'::character varying,
    watermark_text text DEFAULT 'OFFICIAL DIPLOMA'::text,
    watermark_opacity numeric(3,2) DEFAULT 0.08,
    watermark_rotation integer DEFAULT '-25'::integer,
    watermark_scale numeric(3,2) DEFAULT 1.0,
    school_logo_url text,
    show_header boolean DEFAULT true,
    show_footer boolean DEFAULT true,
    margins jsonb DEFAULT '{"top": "20mm", "left": "20mm", "right": "20mm", "bottom": "20mm"}'::jsonb,
    padding jsonb DEFAULT '{"top": "15mm", "left": "15mm", "right": "15mm", "bottom": "15mm"}'::jsonb,
    signatures jsonb DEFAULT '[]'::jsonb,
    custom_css text,
    updated_at timestamp without time zone DEFAULT now()
);


ALTER TABLE public.certificate_templates OWNER TO postgres;

--
-- Name: chart_of_accounts; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.chart_of_accounts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    code character varying(20) NOT NULL,
    name character varying(255) NOT NULL,
    account_type character varying(50) NOT NULL,
    parent_id uuid,
    is_active boolean DEFAULT true,
    created_at timestamp with time zone DEFAULT now(),
    CONSTRAINT chart_of_accounts_account_type_check CHECK (((account_type)::text = ANY ((ARRAY['asset'::character varying, 'liability'::character varying, 'equity'::character varying, 'revenue'::character varying, 'expense'::character varying])::text[])))
);


ALTER TABLE public.chart_of_accounts OWNER TO postgres;

--
-- Name: classes; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.classes (
    id uuid DEFAULT extensions.uuid_generate_v4() NOT NULL,
    organization_id uuid,
    name character varying(100) NOT NULL,
    numeric_order integer DEFAULT 0,
    created_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.classes OWNER TO postgres;

--
-- Name: compiled_results; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.compiled_results (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    student_id uuid,
    term_id uuid,
    academic_year_id uuid,
    total_marks_obtained numeric(7,2),
    total_full_marks numeric(7,2),
    percentage numeric(5,2),
    gpa numeric(3,2),
    letter_grade character varying(5),
    class_rank integer,
    section_rank integer,
    result_status character varying(20) DEFAULT 'pending'::character varying,
    is_published boolean DEFAULT false,
    published_at timestamp without time zone,
    failed_subjects jsonb DEFAULT '[]'::jsonb,
    has_failed_compulsory boolean DEFAULT false,
    merit_position integer,
    created_at timestamp without time zone DEFAULT now(),
    updated_at timestamp without time zone DEFAULT now()
);


ALTER TABLE public.compiled_results OWNER TO postgres;

--
-- Name: fee_categories; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fee_categories (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name character varying(100) NOT NULL,
    description text,
    amount numeric(12,2) DEFAULT 0,
    is_active boolean DEFAULT true,
    created_at timestamp with time zone DEFAULT now(),
    frequency character varying(50) DEFAULT 'monthly'::character varying,
    custom_schedule jsonb,
    created_date date DEFAULT CURRENT_DATE,
    due_day integer DEFAULT 15,
    grace_days integer DEFAULT 0,
    fine_rule_id uuid,
    academic_year_id uuid NOT NULL,
    CONSTRAINT fee_categories_frequency_check CHECK (((frequency)::text = ANY ((ARRAY['monthly'::character varying, 'quarterly'::character varying, 'yearly'::character varying, 'one_time'::character varying, 'custom'::character varying])::text[])))
);


ALTER TABLE public.fee_categories OWNER TO postgres;

--
-- Name: fee_structure_items; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fee_structure_items (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    fee_structure_id uuid,
    category_id uuid,
    amount numeric(12,2) NOT NULL,
    is_optional boolean DEFAULT false,
    created_at timestamp with time zone DEFAULT now(),
    frequency character varying(50) DEFAULT 'monthly'::character varying,
    name character varying(255),
    CONSTRAINT fee_structure_items_amount_check CHECK ((amount >= (0)::numeric))
);


ALTER TABLE public.fee_structure_items OWNER TO postgres;

--
-- Name: fee_structures; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fee_structures (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name character varying(200) NOT NULL,
    academic_year_id uuid,
    class_id uuid,
    total_amount numeric(12,2) DEFAULT 0,
    description text,
    version integer DEFAULT 1,
    is_active boolean DEFAULT true,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.fee_structures OWNER TO postgres;

--
-- Name: fee_student_assignments; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fee_student_assignments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    student_id uuid NOT NULL,
    fee_structure_id uuid NOT NULL,
    academic_year_id uuid NOT NULL,
    assigned_date date DEFAULT CURRENT_DATE NOT NULL,
    effective_from date NOT NULL,
    effective_to date,
    is_active boolean DEFAULT true NOT NULL,
    notes text,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.fee_student_assignments OWNER TO postgres;

--
-- Name: sections; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.sections (
    id uuid DEFAULT extensions.uuid_generate_v4() NOT NULL,
    class_id uuid,
    name character varying(50) NOT NULL,
    capacity integer DEFAULT 40,
    class_teacher_id uuid,
    created_at timestamp with time zone DEFAULT now(),
    organization_id uuid
);


ALTER TABLE public.sections OWNER TO postgres;

--
-- Name: students; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.students (
    id uuid DEFAULT extensions.uuid_generate_v4() NOT NULL,
    organization_id uuid,
    user_id uuid,
    student_id character varying(50) NOT NULL,
    name character varying(255) NOT NULL,
    father_name character varying(255) NOT NULL,
    mother_name character varying(255) NOT NULL,
    name_bn character varying(255),
    father_name_bn character varying(255),
    mother_name_bn character varying(255),
    dob date NOT NULL,
    birth_cert_no character varying(50),
    blood_group character varying(10),
    gender character varying(20) NOT NULL,
    particular_disease text,
    contact character varying(20) NOT NULL,
    address text,
    village character varying(255),
    post_office character varying(255),
    police_station character varying(255),
    district character varying(100),
    class_id uuid NOT NULL,
    section_id uuid NOT NULL,
    class_roll character varying(20),
    academic_year_id uuid,
    admission_date date,
    fathers_contact character varying(20),
    mothers_contact character varying(20),
    email character varying(100),
    whatsapp character varying(20),
    student_photo_url text,
    status character varying(20) DEFAULT 'active'::character varying,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    father_nid_no character varying(100),
    mother_nid_no character varying(100),
    rfid_uid text,
    qr_code text,
    student_group text,
    permanent_village character varying(255),
    permanent_post_office character varying(255),
    permanent_police_station character varying(255),
    permanent_district character varying(100),
    current_fee_structure_id uuid,
    CONSTRAINT students_student_group_check CHECK ((student_group = ANY (ARRAY['science'::text, 'humanities'::text, 'commerce'::text, NULL::text])))
);


ALTER TABLE public.students OWNER TO postgres;

--
-- Name: COLUMN students.student_group; Type: COMMENT; Schema: public; Owner: postgres
--

COMMENT ON COLUMN public.students.student_group IS 'Student group: science, humanities, commerce, or null';


--
-- Name: current_fee_assignments; Type: VIEW; Schema: public; Owner: postgres
--

CREATE VIEW public.current_fee_assignments AS
 SELECT fsa.id AS assignment_id,
    s.id AS student_id,
    s.student_id AS student_number,
    s.name AS student_name,
    s.class_id,
    c.name AS class_name,
    s.section_id,
    sec.name AS section_name,
    fsa.fee_structure_id,
    fs.name AS fee_structure_name,
    fs.total_amount AS structure_total,
    fs.academic_year_id,
    ay.year_name AS academic_year,
    fsa.assigned_date,
    fsa.effective_from,
    fsa.effective_to,
    fsa.is_active,
    fsa.created_at,
    COALESCE(( SELECT jsonb_agg(jsonb_build_object('id', fsi.id, 'category_id', fsi.category_id, 'category_name', fc.name, 'amount', fsi.amount, 'frequency', fsi.frequency)) AS jsonb_agg
           FROM (public.fee_structure_items fsi
             LEFT JOIN public.fee_categories fc ON ((fc.id = fsi.category_id)))
          WHERE (fsi.fee_structure_id = fsa.fee_structure_id)), '[]'::jsonb) AS items,
    ( SELECT count(*) AS count
           FROM public.fee_structure_items
          WHERE (fee_structure_items.fee_structure_id = fsa.fee_structure_id)) AS total_items
   FROM (((((public.fee_student_assignments fsa
     JOIN public.students s ON ((s.id = fsa.student_id)))
     JOIN public.classes c ON ((c.id = s.class_id)))
     LEFT JOIN public.sections sec ON ((sec.id = s.section_id)))
     JOIN public.fee_structures fs ON ((fs.id = fsa.fee_structure_id)))
     JOIN public.academic_years ay ON ((ay.id = fsa.academic_year_id)))
  WHERE ((fsa.is_active = true) AND ((fsa.effective_to IS NULL) OR (fsa.effective_to >= CURRENT_DATE)))
  ORDER BY s.name;


ALTER VIEW public.current_fee_assignments OWNER TO postgres;

--
-- Name: salary_categories; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.salary_categories (
    id uuid DEFAULT extensions.uuid_generate_v4() NOT NULL,
    organization_id uuid,
    name character varying(100) NOT NULL,
    basic numeric(10,2) DEFAULT 0,
    hra numeric(10,2) DEFAULT 0,
    da numeric(10,2) DEFAULT 0,
    allowances numeric(10,2) DEFAULT 0,
    deductions numeric(10,2) DEFAULT 0,
    created_at timestamp with time zone DEFAULT now(),
    is_active boolean DEFAULT true,
    due_day integer DEFAULT 1
);


ALTER TABLE public.salary_categories OWNER TO postgres;

--
-- Name: staff_salaries; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.staff_salaries (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    staff_id uuid,
    salary_category_id uuid,
    basic numeric,
    hra numeric,
    da numeric,
    allowances numeric,
    personal_allowance numeric DEFAULT 0,
    special_allowance numeric DEFAULT 0,
    other_deductions numeric DEFAULT 0,
    effective_from date,
    created_at timestamp without time zone DEFAULT now(),
    effective_to date,
    is_current boolean DEFAULT true,
    version integer DEFAULT 1,
    created_by uuid,
    updated_at timestamp without time zone DEFAULT now(),
    total_salary numeric(12,2) GENERATED ALWAYS AS (((((((COALESCE(basic, (0)::numeric) + COALESCE(hra, (0)::numeric)) + COALESCE(da, (0)::numeric)) + COALESCE(allowances, (0)::numeric)) + COALESCE(personal_allowance, (0)::numeric)) + COALESCE(special_allowance, (0)::numeric)) - COALESCE(other_deductions, (0)::numeric))) STORED,
    CONSTRAINT valid_effective_dates CHECK (((effective_to IS NULL) OR (effective_to >= effective_from)))
);


ALTER TABLE public.staff_salaries OWNER TO postgres;

--
-- Name: current_staff_salaries; Type: VIEW; Schema: public; Owner: postgres
--

CREATE VIEW public.current_staff_salaries AS
 SELECT s.id AS staff_id,
    s.name AS staff_name,
    s.employee_id,
    s.designation,
    s.photo_url,
    s.status,
    ss.id AS salary_id,
    ss.salary_category_id,
    sc.name AS category_name,
    ss.basic,
    ss.hra,
    ss.da,
    ss.allowances,
    ss.personal_allowance,
    ss.special_allowance,
    ss.other_deductions,
    ss.total_salary,
    ss.effective_from,
    ss.is_current,
    ss.version
   FROM ((public.staff s
     LEFT JOIN public.staff_salaries ss ON (((ss.staff_id = s.id) AND (ss.is_current = true))))
     LEFT JOIN public.salary_categories sc ON ((sc.id = ss.salary_category_id)))
  WHERE ((s.status)::text <> 'resigned'::text);


ALTER VIEW public.current_staff_salaries OWNER TO postgres;

--
-- Name: download_items; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.download_items (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    title text NOT NULL,
    subtitle text,
    icon_name text DEFAULT 'FileText'::text,
    icon_color text DEFAULT 'text-rose-500'::text,
    card_bg text DEFAULT 'bg-rose-50 dark:bg-rose-950/30'::text,
    card_border text DEFAULT 'border-rose-200'::text,
    button_bg text DEFAULT 'bg-rose-500'::text,
    file_url text,
    display_order integer DEFAULT 0,
    is_active boolean DEFAULT true,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.download_items OWNER TO postgres;

--
-- Name: exam_settings_new; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.exam_settings_new (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    academic_year_id uuid,
    setting_key character varying(100) NOT NULL,
    setting_value jsonb NOT NULL,
    description text,
    updated_by uuid,
    updated_at timestamp without time zone DEFAULT now()
);


ALTER TABLE public.exam_settings_new OWNER TO postgres;

--
-- Name: exam_subjects; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.exam_subjects (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    term_id uuid,
    class_id uuid,
    section_id uuid,
    subject_id uuid,
    subject_type character varying(20) DEFAULT 'compulsory'::character varying,
    full_marks numeric(5,2) NOT NULL,
    pass_marks numeric(5,2) NOT NULL,
    order_index integer DEFAULT 0,
    created_at timestamp without time zone DEFAULT now()
);


ALTER TABLE public.exam_subjects OWNER TO postgres;

--
-- Name: exam_terms; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.exam_terms (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    academic_year_id uuid,
    name character varying(100) NOT NULL,
    term_code character varying(50) NOT NULL,
    weightage_percentage numeric(5,2) DEFAULT 100.00,
    start_date date,
    end_date date,
    status character varying(20) DEFAULT 'upcoming'::character varying,
    result_status character varying(20) DEFAULT 'draft'::character varying,
    created_at timestamp without time zone DEFAULT now(),
    updated_at timestamp without time zone DEFAULT now()
);


ALTER TABLE public.exam_terms OWNER TO postgres;

--
-- Name: expense_heads; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.expense_heads (
    id uuid DEFAULT extensions.uuid_generate_v4() NOT NULL,
    organization_id uuid,
    name character varying(100) NOT NULL,
    type character varying(50),
    description text,
    created_at timestamp with time zone DEFAULT now(),
    code character varying(50),
    is_active boolean DEFAULT true
);


ALTER TABLE public.expense_heads OWNER TO postgres;

--
-- Name: fee_assignment_history; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fee_assignment_history (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    assignment_id uuid,
    student_id uuid NOT NULL,
    action character varying(50) NOT NULL,
    old_structure_id uuid,
    new_structure_id uuid,
    old_effective_from date,
    new_effective_from date,
    old_effective_to date,
    new_effective_to date,
    old_is_active boolean,
    new_is_active boolean,
    changes jsonb DEFAULT '{}'::jsonb,
    changed_by uuid,
    changed_at timestamp with time zone DEFAULT now() NOT NULL,
    reason text
);


ALTER TABLE public.fee_assignment_history OWNER TO postgres;

--
-- Name: fee_assignment_summary; Type: VIEW; Schema: public; Owner: postgres
--

CREATE VIEW public.fee_assignment_summary AS
 SELECT c.id AS class_id,
    c.name AS class_name,
    count(DISTINCT s.id) AS total_students,
    count(DISTINCT fsa.id) AS assigned_students,
    (count(DISTINCT s.id) - count(DISTINCT fsa.id)) AS unassigned_students,
    count(DISTINCT fs.id) AS distinct_structures_used,
    round((((count(DISTINCT fsa.id))::numeric / (NULLIF(count(DISTINCT s.id), 0))::numeric) * (100)::numeric), 2) AS assignment_percentage
   FROM (((public.classes c
     LEFT JOIN public.students s ON (((s.class_id = c.id) AND ((s.status)::text = 'active'::text))))
     LEFT JOIN public.fee_student_assignments fsa ON (((fsa.student_id = s.id) AND (fsa.is_active = true) AND ((fsa.effective_to IS NULL) OR (fsa.effective_to >= CURRENT_DATE)))))
     LEFT JOIN public.fee_structures fs ON ((fs.id = fsa.fee_structure_id)))
  WHERE (c.id IN ( SELECT DISTINCT students.class_id
           FROM public.students
          WHERE ((students.status)::text = 'active'::text)))
  GROUP BY c.id, c.name
  ORDER BY c.name;


ALTER VIEW public.fee_assignment_summary OWNER TO postgres;

--
-- Name: fee_discounts; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fee_discounts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name character varying(100) NOT NULL,
    type character varying(20),
    value numeric(10,2) NOT NULL,
    applicable_on character varying(50) DEFAULT 'all'::character varying,
    is_active boolean DEFAULT true,
    created_at timestamp without time zone DEFAULT now(),
    applicable_categories jsonb DEFAULT '[]'::jsonb,
    scope_type character varying(20) DEFAULT 'all'::character varying,
    scope_class_id uuid,
    scope_section_id uuid,
    scope_student_ids uuid[] DEFAULT '{}'::uuid[],
    sibling_group_id uuid,
    valid_from date,
    valid_to date,
    CONSTRAINT fee_discounts_scope_type_check CHECK (((scope_type)::text = ANY ((ARRAY['all'::character varying, 'class'::character varying, 'section'::character varying, 'student'::character varying, 'sibling'::character varying])::text[]))),
    CONSTRAINT fee_discounts_type_check CHECK (((type)::text = ANY ((ARRAY['percentage'::character varying, 'fixed'::character varying])::text[])))
);


ALTER TABLE public.fee_discounts OWNER TO postgres;

--
-- Name: fee_invoice_items; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fee_invoice_items (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    invoice_id uuid NOT NULL,
    category_id uuid NOT NULL,
    amount numeric(12,2) NOT NULL,
    discount_amount numeric(12,2) DEFAULT 0,
    paid_amount numeric(12,2) DEFAULT 0,
    due_amount numeric(12,2) NOT NULL,
    status character varying(20) DEFAULT 'pending'::character varying,
    created_at timestamp without time zone DEFAULT now(),
    updated_at timestamp without time zone DEFAULT now(),
    CONSTRAINT fee_invoice_items_status_check CHECK (((status)::text = ANY ((ARRAY['pending'::character varying, 'partial'::character varying, 'paid'::character varying, 'waived'::character varying])::text[])))
);


ALTER TABLE public.fee_invoice_items OWNER TO postgres;

--
-- Name: fee_invoices; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fee_invoices (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    student_id uuid,
    academic_year_id uuid,
    month integer NOT NULL,
    amount numeric(10,2) NOT NULL,
    discount_amount numeric(10,2) DEFAULT 0,
    discount_reason text,
    fine_amount numeric(10,2) DEFAULT 0,
    total numeric(10,2) NOT NULL,
    paid_amount numeric(10,2) DEFAULT 0,
    due_amount numeric(10,2) NOT NULL,
    status character varying(20) DEFAULT 'pending'::character varying,
    due_date date NOT NULL,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    previous_due numeric(12,2) DEFAULT 0,
    version integer DEFAULT 1,
    is_advance_invoice boolean DEFAULT false,
    advance_source_payment_id uuid,
    is_carry_forward boolean DEFAULT false,
    source_invoice_id uuid,
    CONSTRAINT fee_invoices_status_check CHECK (((status)::text = ANY ((ARRAY['pending'::character varying, 'partial'::character varying, 'paid'::character varying])::text[])))
);


ALTER TABLE public.fee_invoices OWNER TO postgres;

--
-- Name: fee_payments; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fee_payments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    fee_transaction_id uuid,
    student_id uuid,
    amount numeric(10,2) NOT NULL,
    payment_method character varying(50) DEFAULT 'cash'::character varying,
    receipt_no character varying(50) NOT NULL,
    note text,
    payment_date timestamp with time zone DEFAULT now(),
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    discount_amount numeric(10,2) DEFAULT 0,
    fine_amount numeric(10,2) DEFAULT 0,
    is_advance boolean DEFAULT false,
    advance_month integer,
    paid_amount numeric(10,2) DEFAULT 0 NOT NULL,
    allocations jsonb
);

ALTER TABLE ONLY public.fee_payments REPLICA IDENTITY FULL;


ALTER TABLE public.fee_payments OWNER TO postgres;

--
-- Name: COLUMN fee_payments.allocations; Type: COMMENT; Schema: public; Owner: postgres
--

COMMENT ON COLUMN public.fee_payments.allocations IS 'Frontend-selected category allocations. Format: [{"category_id": "uuid", "amount": 500}, ...]';


--
-- Name: fee_structure_versions; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fee_structure_versions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    structure_id uuid,
    version integer NOT NULL,
    name character varying(255) NOT NULL,
    categories jsonb NOT NULL,
    description text,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.fee_structure_versions OWNER TO postgres;

--
-- Name: fee_transactions; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fee_transactions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    student_id uuid,
    category_id uuid,
    amount numeric(12,2) NOT NULL,
    paid_amount numeric(12,2) DEFAULT 0,
    payment_date date DEFAULT CURRENT_DATE,
    payment_method character varying(50),
    receipt_no character varying(50),
    status character varying(20) DEFAULT 'pending'::character varying,
    due_date date,
    remarks text,
    created_at timestamp with time zone DEFAULT now(),
    invoice_no character varying(50),
    month character varying(7),
    transaction_type character varying(20) DEFAULT 'regular'::character varying,
    due_amount numeric(12,2) DEFAULT 0,
    discount numeric(10,2) DEFAULT 0,
    fine numeric(10,2) DEFAULT 0,
    discount_id uuid,
    fine_rule_id uuid,
    fee_structure_id uuid,
    updated_at timestamp with time zone DEFAULT now(),
    CONSTRAINT check_transaction_type CHECK (((transaction_type)::text = ANY ((ARRAY['regular'::character varying, 'advance'::character varying, 'adjustment'::character varying])::text[])))
);

ALTER TABLE ONLY public.fee_transactions REPLICA IDENTITY FULL;


ALTER TABLE public.fee_transactions OWNER TO postgres;

--
-- Name: COLUMN fee_transactions.discount_id; Type: COMMENT; Schema: public; Owner: postgres
--

COMMENT ON COLUMN public.fee_transactions.discount_id IS 'Reference to the discount rule applied';


--
-- Name: COLUMN fee_transactions.fine_rule_id; Type: COMMENT; Schema: public; Owner: postgres
--

COMMENT ON COLUMN public.fee_transactions.fine_rule_id IS 'Reference to the fine rule applied';


--
-- Name: finance_heads; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.finance_heads (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_id uuid,
    name character varying(100) NOT NULL,
    type character varying(50),
    description text,
    created_at timestamp with time zone DEFAULT now(),
    code character varying(50),
    is_active boolean DEFAULT true
);


ALTER TABLE public.finance_heads OWNER TO postgres;

--
-- Name: finance_transactions; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.finance_transactions (
    id uuid DEFAULT extensions.uuid_generate_v4() NOT NULL,
    organization_id uuid,
    type character varying(20) NOT NULL,
    head_id uuid,
    amount numeric(10,2) NOT NULL,
    date date NOT NULL,
    description text,
    payment_mode character varying(50),
    reference character varying(100),
    created_at timestamp with time zone DEFAULT now(),
    source_type character varying(50),
    source_id text,
    account_id uuid,
    reference_id text,
    updated_at timestamp with time zone DEFAULT now(),
    is_transfer boolean DEFAULT false,
    CONSTRAINT finance_transactions_type_check CHECK (((type)::text = ANY ((ARRAY['income'::character varying, 'expense'::character varying])::text[])))
);


ALTER TABLE public.finance_transactions OWNER TO postgres;

--
-- Name: financial_accounts; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.financial_accounts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    account_name character varying(100) NOT NULL,
    account_number character varying(50),
    type character varying(50) NOT NULL,
    bank_name character varying(100),
    branch_name character varying(100),
    current_balance numeric(12,2) DEFAULT 0.00,
    is_active boolean DEFAULT true,
    created_at timestamp with time zone DEFAULT now(),
    account_type character varying(20),
    account_id uuid,
    updated_at timestamp with time zone DEFAULT now(),
    account_category character varying(20) DEFAULT 'asset'::character varying,
    is_balance_sheet boolean DEFAULT true,
    CONSTRAINT financial_accounts_account_category_check CHECK (((account_category)::text = ANY ((ARRAY['asset'::character varying, 'current_asset'::character varying, 'fixed_asset'::character varying, 'liability'::character varying, 'payable'::character varying, 'loan'::character varying, 'equity'::character varying, 'capital'::character varying, 'drawing'::character varying, 'revenue'::character varying, 'expense'::character varying])::text[]))),
    CONSTRAINT financial_accounts_account_type_check CHECK (((account_type)::text = ANY ((ARRAY['cash'::character varying, 'bank'::character varying, 'mobile_bank'::character varying])::text[]))),
    CONSTRAINT financial_accounts_type_check CHECK (((type)::text = ANY ((ARRAY['cash'::character varying, 'bank'::character varying, 'mobile_bank'::character varying])::text[])))
);


ALTER TABLE public.financial_accounts OWNER TO postgres;

--
-- Name: COLUMN financial_accounts.account_category; Type: COMMENT; Schema: public; Owner: postgres
--

COMMENT ON COLUMN public.financial_accounts.account_category IS 'Balance Sheet classification: asset | liability | equity';


--
-- Name: COLUMN financial_accounts.is_balance_sheet; Type: COMMENT; Schema: public; Owner: postgres
--

COMMENT ON COLUMN public.financial_accounts.is_balance_sheet IS 'If true, appears in Balance Sheet report (default: true)';


--
-- Name: financial_years; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.financial_years (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    year_name character varying(20) NOT NULL,
    start_date date NOT NULL,
    end_date date NOT NULL,
    is_closed boolean DEFAULT false,
    closed_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.financial_years OWNER TO postgres;

--
-- Name: fine_rules; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fine_rules (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name character varying(100) NOT NULL,
    days_delay integer NOT NULL,
    fine_type character varying(20),
    fine_value numeric(10,2) NOT NULL,
    max_fine numeric(10,2),
    is_active boolean DEFAULT true,
    created_at timestamp without time zone DEFAULT now(),
    CONSTRAINT fine_rules_fine_type_check CHECK (((fine_type)::text = ANY ((ARRAY['percentage'::character varying, 'fixed'::character varying])::text[])))
);


ALTER TABLE public.fine_rules OWNER TO postgres;

--
-- Name: gallery_images; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.gallery_images (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    image_url text NOT NULL,
    caption text,
    alt_text text DEFAULT 'School gallery image'::text,
    display_order integer DEFAULT 0,
    is_active boolean DEFAULT true,
    created_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.gallery_images OWNER TO postgres;

--
-- Name: grading_rules; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.grading_rules (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    academic_year_id uuid,
    grade_name character varying(5) NOT NULL,
    min_mark numeric(5,2) NOT NULL,
    max_mark numeric(5,2) NOT NULL,
    grade_point numeric(3,2) NOT NULL,
    remarks character varying(50),
    is_default boolean DEFAULT false,
    is_active boolean DEFAULT true,
    created_at timestamp without time zone DEFAULT now()
);


ALTER TABLE public.grading_rules OWNER TO postgres;

--
-- Name: grading_system; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.grading_system (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    grade_name character varying(5) NOT NULL,
    min_mark numeric(5,2) NOT NULL,
    max_mark numeric(5,2) NOT NULL,
    grade_point numeric(3,2) NOT NULL,
    remarks text,
    is_active boolean DEFAULT true,
    created_at timestamp without time zone DEFAULT now(),
    updated_at timestamp without time zone DEFAULT now()
);


ALTER TABLE public.grading_system OWNER TO postgres;

--
-- Name: income_heads; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.income_heads (
    id uuid DEFAULT extensions.uuid_generate_v4() NOT NULL,
    organization_id uuid,
    name character varying(100) NOT NULL,
    type character varying(50),
    description text,
    created_at timestamp with time zone DEFAULT now(),
    code character varying(50),
    is_active boolean DEFAULT true
);


ALTER TABLE public.income_heads OWNER TO postgres;

--
-- Name: inventory_categories; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.inventory_categories (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name character varying(100) NOT NULL,
    description text,
    created_at timestamp with time zone DEFAULT now(),
    item_type character varying(20),
    is_active boolean DEFAULT true,
    CONSTRAINT inventory_categories_item_type_check CHECK (((item_type)::text = ANY ((ARRAY['asset'::character varying, 'consumable'::character varying, 'saleable'::character varying])::text[])))
);


ALTER TABLE public.inventory_categories OWNER TO postgres;

--
-- Name: inventory_issuance_items; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.inventory_issuance_items (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    issuance_id uuid,
    item_id uuid,
    quantity numeric(10,2) NOT NULL,
    created_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.inventory_issuance_items OWNER TO postgres;

--
-- Name: inventory_issuances; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.inventory_issuances (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    issue_no character varying(50) NOT NULL,
    issued_to_staff_id uuid,
    issued_date date DEFAULT CURRENT_DATE,
    purpose text,
    status character varying(20) DEFAULT 'issued'::character varying,
    created_at timestamp with time zone DEFAULT now(),
    issuance_no character varying(50),
    item_id uuid,
    item_type character varying(20),
    issued_to_type character varying(20),
    issued_to_id uuid,
    issued_to_name character varying(200),
    quantity numeric(15,2),
    unit character varying(20),
    issuance_date date,
    CONSTRAINT inventory_issuances_issued_to_type_check CHECK (((issued_to_type)::text = ANY ((ARRAY['staff'::character varying, 'student'::character varying])::text[]))),
    CONSTRAINT inventory_issuances_item_type_check CHECK (((item_type)::text = ANY ((ARRAY['asset'::character varying, 'consumable'::character varying, 'saleable'::character varying])::text[]))),
    CONSTRAINT inventory_issuances_status_check CHECK (((status)::text = ANY ((ARRAY['requested'::character varying, 'approved'::character varying, 'issued'::character varying, 'returned'::character varying])::text[])))
);


ALTER TABLE public.inventory_issuances OWNER TO postgres;

--
-- Name: inventory_items; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.inventory_items (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    item_code character varying(50) NOT NULL,
    name character varying(255) NOT NULL,
    category_id uuid,
    item_type character varying(50) NOT NULL,
    unit character varying(20) DEFAULT 'Pcs'::character varying,
    purchase_price numeric(10,2) DEFAULT 0.00,
    selling_price numeric(10,2) DEFAULT 0.00,
    current_stock numeric(10,2) DEFAULT 0.00,
    reorder_level numeric(10,2) DEFAULT 5.00,
    location_rack character varying(100),
    created_at timestamp with time zone DEFAULT now(),
    is_active boolean DEFAULT true,
    CONSTRAINT inventory_items_item_type_check CHECK (((item_type)::text = ANY ((ARRAY['asset'::character varying, 'consumable'::character varying, 'saleable'::character varying])::text[])))
);


ALTER TABLE public.inventory_items OWNER TO postgres;

--
-- Name: inventory_purchase_items; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.inventory_purchase_items (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    purchase_id uuid,
    item_id uuid,
    quantity numeric(10,2) NOT NULL,
    unit_price numeric(10,2) NOT NULL,
    total_price numeric(12,2) NOT NULL,
    created_at timestamp with time zone DEFAULT now(),
    purchase_price numeric(15,2)
);


ALTER TABLE public.inventory_purchase_items OWNER TO postgres;

--
-- Name: inventory_purchases; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.inventory_purchases (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    purchase_no character varying(50) NOT NULL,
    supplier_id uuid,
    purchase_date date DEFAULT CURRENT_DATE,
    total_amount numeric(12,2) DEFAULT 0.00,
    paid_amount numeric(12,2) DEFAULT 0.00,
    due_amount numeric(12,2) DEFAULT 0.00,
    voucher_id uuid,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now(),
    status character varying(20) DEFAULT 'pending'::character varying,
    narration text,
    CONSTRAINT inventory_purchases_status_check CHECK (((status)::text = ANY ((ARRAY['pending'::character varying, 'received'::character varying, 'cancelled'::character varying])::text[])))
);


ALTER TABLE public.inventory_purchases OWNER TO postgres;

--
-- Name: inventory_sale_items; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.inventory_sale_items (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    sale_id uuid,
    item_id uuid,
    quantity numeric(10,2) NOT NULL,
    unit_price numeric(10,2) NOT NULL,
    total_price numeric(12,2) NOT NULL,
    created_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.inventory_sale_items OWNER TO postgres;

--
-- Name: inventory_sales; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.inventory_sales (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    invoice_no character varying(50) NOT NULL,
    student_id uuid,
    sale_date date DEFAULT CURRENT_DATE,
    subtotal numeric(12,2) DEFAULT 0.00,
    discount numeric(12,2) DEFAULT 0.00,
    net_amount numeric(12,2) DEFAULT 0.00,
    paid_amount numeric(12,2) DEFAULT 0.00,
    due_amount numeric(12,2) DEFAULT 0.00,
    voucher_id uuid,
    created_at timestamp with time zone DEFAULT now(),
    sale_no character varying(50),
    status character varying(20) DEFAULT 'completed'::character varying,
    narration text,
    CONSTRAINT inventory_sales_status_check CHECK (((status)::text = ANY ((ARRAY['completed'::character varying, 'cancelled'::character varying, 'returned'::character varying])::text[])))
);


ALTER TABLE public.inventory_sales OWNER TO postgres;

--
-- Name: inventory_stock_movements; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.inventory_stock_movements (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    item_id uuid NOT NULL,
    academic_year_id uuid,
    movement_type character varying(20) NOT NULL,
    quantity numeric NOT NULL,
    unit_cost numeric,
    reference_type character varying(50),
    reference_id uuid,
    movement_date date DEFAULT CURRENT_DATE,
    notes text,
    created_at timestamp with time zone DEFAULT now(),
    created_by uuid,
    CONSTRAINT inventory_stock_movements_movement_type_check CHECK (((movement_type)::text = ANY ((ARRAY['opening'::character varying, 'purchase'::character varying, 'sale'::character varying, 'issue'::character varying, 'return'::character varying, 'adjustment'::character varying, 'damage'::character varying])::text[])))
);


ALTER TABLE public.inventory_stock_movements OWNER TO postgres;

--
-- Name: inventory_suppliers; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.inventory_suppliers (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    company_name character varying(255) NOT NULL,
    contact_person character varying(100),
    phone character varying(20),
    email character varying(100),
    address text,
    current_due numeric(12,2) DEFAULT 0.00,
    created_at timestamp with time zone DEFAULT now(),
    status character varying(20) DEFAULT 'active'::character varying
);


ALTER TABLE public.inventory_suppliers OWNER TO postgres;

--
-- Name: inventory_transactions; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.inventory_transactions (
    id uuid DEFAULT extensions.uuid_generate_v4() NOT NULL,
    product_id uuid,
    type character varying(20) NOT NULL,
    quantity integer NOT NULL,
    price numeric(10,2),
    date date NOT NULL,
    remarks text,
    created_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.inventory_transactions OWNER TO postgres;

--
-- Name: journal_entries; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.journal_entries (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    voucher_id uuid,
    account_id uuid,
    debit numeric(12,2) DEFAULT 0.00,
    credit numeric(12,2) DEFAULT 0.00,
    description text,
    created_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.journal_entries OWNER TO postgres;

--
-- Name: landing_committee; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.landing_committee (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    role text NOT NULL,
    phone text,
    photo_url text,
    display_order integer DEFAULT 0,
    is_active boolean DEFAULT true,
    created_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.landing_committee OWNER TO postgres;

--
-- Name: landing_settings; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.landing_settings (
    id integer DEFAULT 1 NOT NULL,
    hero_image_url text,
    hero_caption text,
    hero_badge_text text,
    tagline text,
    director_name text,
    director_title text DEFAULT 'Director'::text,
    director_quote text,
    director_photo_url text,
    head_teacher_name text,
    head_teacher_title text DEFAULT 'Head Teacher'::text,
    head_teacher_quote text,
    head_teacher_photo_url text,
    goals jsonb DEFAULT '[]'::jsonb NOT NULL,
    targets jsonb DEFAULT '[]'::jsonb NOT NULL,
    meta_title text,
    meta_description text,
    meta_keywords text,
    favicon_url text,
    footer_text text,
    google_map_embed_url text,
    facebook_url text,
    youtube_url text,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    medium_title text DEFAULT 'বাংলা ও ইংরেজি'::text,
    medium_subtitle text DEFAULT '(প্রাথমিক মাধ্যম)'::text,
    medium_quote text DEFAULT 'মাতৃভাষার ভিত্তিতে ইংরেজিতে দক্ষতা, এটাই আমাদের লক্ষ্য।'::text,
    hero_image_url_1 text,
    hero_image_url_2 text,
    hero_image_url_3 text,
    hero_image_url_4 text,
    CONSTRAINT landing_settings_singleton CHECK ((id = 1))
);


ALTER TABLE public.landing_settings OWNER TO postgres;

--
-- Name: leave_balances; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.leave_balances (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    staff_id uuid NOT NULL,
    category_name text NOT NULL,
    total_days integer DEFAULT 0,
    used_days integer DEFAULT 0,
    remaining_days integer DEFAULT 0,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.leave_balances OWNER TO postgres;

--
-- Name: leave_categories; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.leave_categories (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name character varying(100) NOT NULL,
    days_per_year integer DEFAULT 0 NOT NULL,
    created_at timestamp without time zone DEFAULT now()
);


ALTER TABLE public.leave_categories OWNER TO postgres;

--
-- Name: leaves; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.leaves (
    id uuid DEFAULT extensions.uuid_generate_v4() NOT NULL,
    staff_id uuid,
    type character varying(50) NOT NULL,
    start_date date NOT NULL,
    end_date date NOT NULL,
    reason text,
    status character varying(20) DEFAULT 'pending'::character varying,
    approved_by uuid,
    approved_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now(),
    user_type text DEFAULT 'staff'::text,
    student_id uuid,
    updated_at timestamp with time zone DEFAULT now(),
    CONSTRAINT check_leave_user_identity CHECK ((((user_type = 'student'::text) AND (student_id IS NOT NULL)) OR ((user_type = 'staff'::text) AND (staff_id IS NOT NULL)))),
    CONSTRAINT leaves_status_check CHECK (((status)::text = ANY ((ARRAY['pending'::character varying, 'approved'::character varying, 'rejected'::character varying])::text[]))),
    CONSTRAINT leaves_user_type_check CHECK ((user_type = ANY (ARRAY['student'::text, 'staff'::text])))
);


ALTER TABLE public.leaves OWNER TO postgres;

--
-- Name: migration_log; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.migration_log (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    migration_name character varying(100) NOT NULL,
    executed_at timestamp with time zone DEFAULT now(),
    status character varying(20) DEFAULT 'success'::character varying,
    details text
);


ALTER TABLE public.migration_log OWNER TO postgres;

--
-- Name: notices; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.notices (
    id uuid DEFAULT extensions.uuid_generate_v4() NOT NULL,
    title text NOT NULL,
    content text NOT NULL,
    type text DEFAULT 'general'::text,
    pinned boolean DEFAULT false,
    created_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.notices OWNER TO postgres;

--
-- Name: notification_history; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.notification_history (
    id uuid DEFAULT extensions.uuid_generate_v4() NOT NULL,
    student_id uuid,
    guardian_name text,
    channel text NOT NULL,
    message text NOT NULL,
    status text NOT NULL,
    created_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.notification_history OWNER TO postgres;

--
-- Name: notification_settings; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.notification_settings (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    enable_sms boolean DEFAULT false,
    enable_email boolean DEFAULT true,
    payment_notification boolean DEFAULT true,
    advance_notification boolean DEFAULT true,
    increment_notification boolean DEFAULT true,
    promotion_notification boolean DEFAULT true,
    sms_api_key text,
    sms_sender_id text,
    email_host text,
    email_port text,
    email_user text,
    email_pass text,
    created_at timestamp without time zone DEFAULT now(),
    updated_at timestamp without time zone DEFAULT now()
);


ALTER TABLE public.notification_settings OWNER TO postgres;

--
-- Name: notifications; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.notifications (
    id uuid DEFAULT extensions.uuid_generate_v4() NOT NULL,
    organization_id uuid,
    type character varying(50),
    title character varying(255) NOT NULL,
    message text,
    recipient_type character varying(50),
    recipient_id uuid,
    sent_at timestamp with time zone,
    is_read boolean DEFAULT false,
    created_at timestamp with time zone DEFAULT now(),
    status text DEFAULT 'sent'::text,
    channel text DEFAULT 'general'::text
);


ALTER TABLE public.notifications OWNER TO postgres;

--
-- Name: organizations; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.organizations (
    id uuid DEFAULT extensions.uuid_generate_v4() NOT NULL,
    name character varying(255) NOT NULL,
    address text,
    phone character varying(20),
    email character varying(100),
    logo_url text,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.organizations OWNER TO postgres;

--
-- Name: payment_allocations; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.payment_allocations (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    payment_id uuid NOT NULL,
    category_id uuid,
    amount numeric(12,2) DEFAULT 0 NOT NULL,
    month text,
    allocation_type text,
    created_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.payment_allocations OWNER TO postgres;

--
-- Name: payment_refunds; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.payment_refunds (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    payment_id uuid NOT NULL,
    invoice_id uuid NOT NULL,
    refund_amount numeric(12,2) NOT NULL,
    refund_date timestamp without time zone DEFAULT now(),
    reason text,
    status character varying(20) DEFAULT 'pending'::character varying,
    approved_by uuid,
    approved_at timestamp without time zone,
    processed_at timestamp without time zone,
    created_at timestamp without time zone DEFAULT now(),
    CONSTRAINT refund_status_check CHECK (((status)::text = ANY ((ARRAY['pending'::character varying, 'approved'::character varying, 'rejected'::character varying, 'completed'::character varying])::text[])))
);


ALTER TABLE public.payment_refunds OWNER TO postgres;

--
-- Name: pending_admissions; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.pending_admissions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    reference_no character varying(50) NOT NULL,
    name character varying(255) NOT NULL,
    name_bn character varying(255),
    father_name character varying(255) NOT NULL,
    mother_name character varying(255) NOT NULL,
    dob date NOT NULL,
    gender character varying(20) NOT NULL,
    blood_group character varying(10),
    particular_disease text,
    birth_cert_no character varying(50),
    class_id uuid,
    section_id uuid,
    academic_year_id uuid,
    village character varying(255),
    post_office character varying(255),
    police_station character varying(255),
    district character varying(100),
    permanent_village character varying(255),
    permanent_post_office character varying(255),
    permanent_police_station character varying(255),
    permanent_district character varying(100),
    contact character varying(20) NOT NULL,
    fathers_contact character varying(20),
    mothers_contact character varying(20),
    email character varying(100),
    whatsapp character varying(20),
    photo_url text,
    status character varying(20) DEFAULT 'pending'::character varying,
    rejection_reason text,
    source character varying(50) DEFAULT 'public_form'::character varying,
    applied_at timestamp with time zone DEFAULT now(),
    reviewed_by uuid,
    reviewed_at timestamp with time zone,
    approved_student_id uuid,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    father_name_bn character varying(255),
    mother_name_bn character varying(255),
    father_nid_no character varying(100),
    mother_nid_no character varying(100),
    CONSTRAINT pending_admissions_gender_check CHECK (((gender)::text = ANY ((ARRAY['male'::character varying, 'female'::character varying, 'other'::character varying])::text[]))),
    CONSTRAINT pending_admissions_status_check CHECK (((status)::text = ANY ((ARRAY['pending'::character varying, 'reviewing'::character varying, 'approved'::character varying, 'rejected'::character varying])::text[])))
);


ALTER TABLE public.pending_admissions OWNER TO postgres;

--
-- Name: pending_auth_creation; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.pending_auth_creation (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    entity_type text NOT NULL,
    entity_id uuid NOT NULL,
    email text NOT NULL,
    full_name text NOT NULL,
    role text NOT NULL,
    status text DEFAULT 'pending'::text,
    attempts integer DEFAULT 0,
    last_error text,
    created_at timestamp with time zone DEFAULT now(),
    processed_at timestamp with time zone,
    CONSTRAINT pending_auth_creation_entity_type_check CHECK ((entity_type = ANY (ARRAY['staff'::text, 'student'::text]))),
    CONSTRAINT pending_auth_creation_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'processing'::text, 'completed'::text, 'failed'::text])))
);


ALTER TABLE public.pending_auth_creation OWNER TO postgres;

--
-- Name: products; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.products (
    id uuid DEFAULT extensions.uuid_generate_v4() NOT NULL,
    organization_id uuid,
    name character varying(255) NOT NULL,
    sku character varying(50),
    category character varying(100),
    description text,
    purchase_price numeric(10,2),
    sale_price numeric(10,2),
    quantity integer DEFAULT 0,
    min_quantity integer DEFAULT 0,
    unit character varying(20),
    photo_url text,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.products OWNER TO postgres;

--
-- Name: profiles; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.profiles (
    id uuid NOT NULL,
    email character varying(255) NOT NULL,
    full_name character varying(255),
    phone character varying(20),
    avatar_url text,
    organization_id uuid,
    role character varying(50) DEFAULT 'admin'::character varying,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    nid_no text,
    blood_group text,
    gender text,
    dob date,
    father_name text,
    mother_name text,
    address text,
    CONSTRAINT profiles_role_check CHECK (((role)::text = ANY ((ARRAY['admin'::character varying, 'teacher'::character varying, 'staff'::character varying, 'accountant'::character varying, 'store'::character varying, 'student'::character varying, 'user'::character varying])::text[])))
);


ALTER TABLE public.profiles OWNER TO postgres;

--
-- Name: questions; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.questions (
    id uuid DEFAULT extensions.uuid_generate_v4() NOT NULL,
    organization_id uuid,
    subject_id uuid,
    type character varying(20) NOT NULL,
    question text NOT NULL,
    options jsonb,
    correct_answer text,
    marks integer DEFAULT 1,
    difficulty character varying(20) DEFAULT 'medium'::character varying,
    tags text[],
    created_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.questions OWNER TO postgres;

--
-- Name: result_publish_log; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.result_publish_log (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    term_id uuid,
    class_id uuid,
    section_id uuid,
    published_by uuid,
    published_at timestamp without time zone DEFAULT now(),
    notification_sent boolean DEFAULT false,
    notes text
);


ALTER TABLE public.result_publish_log OWNER TO postgres;

--
-- Name: role_menu_permissions; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.role_menu_permissions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    role text NOT NULL,
    menu_key text NOT NULL,
    can_view boolean DEFAULT true,
    can_manage boolean DEFAULT false,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.role_menu_permissions OWNER TO postgres;

--
-- Name: roles; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.roles (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name character varying(50) NOT NULL,
    permissions jsonb DEFAULT '[]'::jsonb,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.roles OWNER TO postgres;

--
-- Name: salary_advances; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.salary_advances (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    staff_id uuid,
    amount numeric(10,2) NOT NULL,
    advance_date date NOT NULL,
    reason text,
    total_installments integer DEFAULT 1,
    paid_installments integer DEFAULT 0,
    installment_amount numeric(10,2),
    status text DEFAULT 'pending'::text,
    created_at timestamp without time zone DEFAULT now()
);


ALTER TABLE public.salary_advances OWNER TO postgres;

--
-- Name: salary_balances; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.salary_balances (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    staff_id uuid,
    month text NOT NULL,
    year integer NOT NULL,
    expected_salary numeric(10,2) NOT NULL,
    paid_amount numeric(10,2) DEFAULT 0,
    balance numeric(10,2) DEFAULT 0,
    adjustment_from text,
    status text DEFAULT 'pending'::text,
    created_at timestamp without time zone DEFAULT now(),
    updated_at timestamp without time zone DEFAULT now(),
    due_amount numeric DEFAULT 0,
    due_date date NOT NULL
);


ALTER TABLE public.salary_balances OWNER TO postgres;

--
-- Name: salary_increments; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.salary_increments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    staff_id uuid,
    old_salary numeric(10,2) NOT NULL,
    new_salary numeric(10,2) NOT NULL,
    increment_percentage numeric(5,2),
    effective_from date NOT NULL,
    reason text,
    created_by uuid,
    created_at timestamp without time zone DEFAULT now()
);


ALTER TABLE public.salary_increments OWNER TO postgres;

--
-- Name: salary_notifications; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.salary_notifications (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    staff_id uuid,
    type text NOT NULL,
    title text NOT NULL,
    message text NOT NULL,
    sent_via text DEFAULT 'email'::text,
    sent_at timestamp without time zone DEFAULT now(),
    status text DEFAULT 'sent'::text,
    is_read boolean DEFAULT false,
    created_at timestamp without time zone DEFAULT now()
);


ALTER TABLE public.salary_notifications OWNER TO postgres;

--
-- Name: salary_payments; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.salary_payments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    staff_id uuid,
    amount numeric(10,2) NOT NULL,
    month text NOT NULL,
    year integer NOT NULL,
    payment_date date NOT NULL,
    payment_method text DEFAULT 'cash'::text,
    status text DEFAULT 'paid'::text,
    created_at timestamp without time zone DEFAULT now()
);


ALTER TABLE public.salary_payments OWNER TO postgres;

--
-- Name: salary_promotions; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.salary_promotions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    staff_id uuid,
    old_designation text NOT NULL,
    new_designation text NOT NULL,
    old_salary_category_id uuid,
    new_salary_category_id uuid,
    effective_from date NOT NULL,
    increment_amount numeric(10,2),
    reason text,
    created_at timestamp without time zone DEFAULT now()
);


ALTER TABLE public.salary_promotions OWNER TO postgres;

--
-- Name: salary_version_history; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.salary_version_history (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    salary_id uuid,
    staff_id uuid,
    old_total numeric(12,2),
    new_total numeric(12,2),
    changed_by uuid,
    change_reason text,
    changed_at timestamp without time zone DEFAULT now()
);


ALTER TABLE public.salary_version_history OWNER TO postgres;

--
-- Name: scholarship_applications; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.scholarship_applications (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    student_id uuid NOT NULL,
    discount_id uuid NOT NULL,
    academic_year_id uuid NOT NULL,
    percentage numeric(5,2) NOT NULL,
    amount numeric(12,2),
    reason text,
    approved_by uuid,
    approved_at timestamp without time zone,
    valid_from date,
    valid_to date,
    status character varying(20) DEFAULT 'pending'::character varying,
    created_at timestamp without time zone DEFAULT now(),
    updated_at timestamp without time zone DEFAULT now(),
    CONSTRAINT scholarship_status_check CHECK (((status)::text = ANY ((ARRAY['pending'::character varying, 'approved'::character varying, 'rejected'::character varying, 'expired'::character varying])::text[])))
);


ALTER TABLE public.scholarship_applications OWNER TO postgres;

--
-- Name: school_features; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.school_features (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    title text NOT NULL,
    description text,
    icon_name text DEFAULT 'Sparkles'::text NOT NULL,
    color_class text DEFAULT 'bg-[#0a4d8c]'::text,
    display_order integer DEFAULT 0,
    is_active boolean DEFAULT true,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.school_features OWNER TO postgres;

--
-- Name: school_settings; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.school_settings (
    id integer NOT NULL,
    school_name character varying(255) DEFAULT 'Shapla Kindergarten & Pre-cadet'::character varying,
    school_address text DEFAULT 'Nowtala, Madhaiya Bazar, Chandina, Cumilla'::text,
    school_phone character varying(50) DEFAULT '01923253454'::character varying,
    school_email character varying(255) DEFAULT 'shapla.kindergarten@gmail.com'::character varying,
    school_logo text,
    school_watermark text,
    created_at timestamp without time zone DEFAULT now(),
    updated_at timestamp without time zone DEFAULT now(),
    half_day_after time without time zone DEFAULT '11:00:00'::time without time zone,
    is_friday_off boolean DEFAULT true,
    is_saturday_off boolean DEFAULT false,
    sms_notification_enabled boolean DEFAULT true,
    school_start_time time without time zone DEFAULT '08:00:00'::time without time zone,
    late_after time without time zone DEFAULT '08:15:00'::time without time zone,
    school_end_time time without time zone DEFAULT '14:00:00'::time without time zone
);


ALTER TABLE public.school_settings OWNER TO postgres;

--
-- Name: school_settings_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public.school_settings_id_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE public.school_settings_id_seq OWNER TO postgres;

--
-- Name: school_settings_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public.school_settings_id_seq OWNED BY public.school_settings.id;


--
-- Name: sibling_groups; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.sibling_groups (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    group_name character varying(100),
    created_at timestamp without time zone DEFAULT now()
);


ALTER TABLE public.sibling_groups OWNER TO postgres;

--
-- Name: staff_attendance; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.staff_attendance (
    id uuid DEFAULT extensions.uuid_generate_v4() NOT NULL,
    staff_id uuid,
    date date NOT NULL,
    status character varying(20) NOT NULL,
    remarks text,
    created_at timestamp with time zone DEFAULT now(),
    check_in time without time zone,
    check_out time without time zone,
    academic_year_id uuid,
    CONSTRAINT staff_attendance_status_check CHECK (((status)::text = ANY ((ARRAY['present'::character varying, 'absent'::character varying, 'late'::character varying, 'leave'::character varying, 'holiday'::character varying, 'active'::character varying, 'inactive'::character varying])::text[])))
);


ALTER TABLE public.staff_attendance OWNER TO postgres;

--
-- Name: student_attendance; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.student_attendance (
    id uuid DEFAULT extensions.uuid_generate_v4() NOT NULL,
    student_id uuid,
    date date NOT NULL,
    status character varying(20) NOT NULL,
    remarks text,
    created_at timestamp with time zone DEFAULT now(),
    marked_by text,
    marked_via text DEFAULT 'manual'::text,
    check_in time without time zone,
    check_out time without time zone,
    academic_year_id uuid,
    CONSTRAINT student_attendance_status_check CHECK (((status)::text = ANY ((ARRAY['present'::character varying, 'absent'::character varying, 'late'::character varying, 'leave'::character varying, 'holiday'::character varying, 'Present'::character varying, 'Absent'::character varying])::text[])))
);


ALTER TABLE public.student_attendance OWNER TO postgres;

--
-- Name: student_enrollments; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.student_enrollments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    student_id uuid NOT NULL,
    academic_year_id uuid NOT NULL,
    class_id uuid NOT NULL,
    section_id uuid,
    roll_no character varying(20),
    enrollment_status character varying(20) DEFAULT 'active'::character varying,
    enrolled_on date DEFAULT CURRENT_DATE,
    promoted_from_enrollment_id uuid,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    CONSTRAINT student_enrollments_enrollment_status_check CHECK (((enrollment_status)::text = ANY ((ARRAY['active'::character varying, 'promoted'::character varying, 'retained'::character varying, 'transferred'::character varying, 'withdrawn'::character varying, 'graduated'::character varying])::text[])))
);


ALTER TABLE public.student_enrollments OWNER TO postgres;

--
-- Name: student_fee_advance; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.student_fee_advance (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    student_id uuid NOT NULL,
    category_id uuid NOT NULL,
    payment_id uuid,
    amount numeric(12,2) DEFAULT 0 NOT NULL,
    remaining_balance numeric(12,2) DEFAULT 0 NOT NULL,
    source_academic_year_id uuid,
    status text DEFAULT 'pending'::text,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    CONSTRAINT student_fee_advance_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'used'::text, 'expired'::text])))
);


ALTER TABLE public.student_fee_advance OWNER TO postgres;

--
-- Name: student_fee_dues; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.student_fee_dues (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    student_id uuid NOT NULL,
    category_id uuid,
    academic_year_id uuid NOT NULL,
    month text NOT NULL,
    expected_amount numeric(12,2) DEFAULT 0 NOT NULL,
    paid_amount numeric(12,2) DEFAULT 0 NOT NULL,
    due_amount numeric(12,2) DEFAULT 0 NOT NULL,
    discount_amount numeric(12,2) DEFAULT 0 NOT NULL,
    fine_amount numeric(12,2) DEFAULT 0 NOT NULL,
    status text DEFAULT 'pending'::text,
    due_date date NOT NULL,
    paid_date date,
    is_advance boolean DEFAULT false,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.student_fee_dues OWNER TO postgres;

--
-- Name: student_leave_attachments; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.student_leave_attachments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    leave_id uuid,
    file_path text NOT NULL,
    file_name character varying(255),
    uploaded_at timestamp with time zone DEFAULT now()
);


ALTER TABLE public.student_leave_attachments OWNER TO postgres;

--
-- Name: student_leaves; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.student_leaves (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    student_id uuid NOT NULL,
    leave_type character varying(50) NOT NULL,
    start_date date NOT NULL,
    end_date date NOT NULL,
    reason text NOT NULL,
    status character varying(20) DEFAULT 'Pending'::character varying,
    approved_by uuid,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    CONSTRAINT student_leaves_status_check CHECK (((status)::text = ANY ((ARRAY['Pending'::character varying, 'Approved'::character varying, 'Rejected'::character varying])::text[])))
);


ALTER TABLE public.student_leaves OWNER TO postgres;

--
-- Name: student_marks_new; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.student_marks_new (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    student_id uuid,
    term_id uuid,
    exam_subject_id uuid,
    marks_obtained numeric(5,2) DEFAULT 0,
    is_absent boolean DEFAULT false,
    entry_status character varying(20) DEFAULT 'draft'::character varying,
    entered_by uuid,
    entered_at timestamp without time zone DEFAULT now(),
    locked_by uuid,
    locked_at timestamp without time zone,
    remarks text,
    created_at timestamp without time zone DEFAULT now(),
    updated_at timestamp without time zone DEFAULT now()
);


ALTER TABLE public.student_marks_new OWNER TO postgres;

--
-- Name: student_overview; Type: VIEW; Schema: public; Owner: postgres
--

CREATE VIEW public.student_overview AS
 SELECT s.id,
    s.student_id,
    s.name,
    s.name_bn,
    s.father_name,
    s.mother_name,
    s.dob,
    s.gender,
    s.contact,
    s.email,
    s.village,
    s.post_office,
    s.police_station,
    s.district,
    s.permanent_village,
    s.permanent_post_office,
    s.permanent_police_station,
    s.permanent_district,
    c.name AS class_name,
    sec.name AS section_name,
    s.class_roll,
    ay.name AS academic_year_name,
    s.admission_date,
    s.status,
    s.created_at,
    s.student_photo_url
   FROM (((public.students s
     LEFT JOIN public.classes c ON ((c.id = s.class_id)))
     LEFT JOIN public.sections sec ON ((sec.id = s.section_id)))
     LEFT JOIN public.academic_years ay ON ((ay.id = s.academic_year_id)))
  WHERE ((s.status)::text = 'active'::text);


ALTER VIEW public.student_overview OWNER TO postgres;

--
-- Name: student_siblings; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.student_siblings (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    student_id uuid,
    sibling_group_id uuid,
    created_at timestamp without time zone DEFAULT now()
);


ALTER TABLE public.student_siblings OWNER TO postgres;

--
-- Name: subjects; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.subjects (
    id uuid DEFAULT extensions.uuid_generate_v4() NOT NULL,
    organization_id uuid,
    name character varying(100) NOT NULL,
    code character varying(20),
    class_id uuid,
    created_at timestamp with time zone DEFAULT now(),
    subject_type text,
    CONSTRAINT subjects_subject_type_check CHECK ((subject_type = ANY (ARRAY['compulsory'::text, 'elective'::text, 'group_science'::text, 'group_humanities'::text, 'group_commerce'::text, NULL::text])))
);


ALTER TABLE public.subjects OWNER TO postgres;

--
-- Name: COLUMN subjects.subject_type; Type: COMMENT; Schema: public; Owner: postgres
--

COMMENT ON COLUMN public.subjects.subject_type IS 'Subject type: compulsory, elective, group_science, group_humanities, group_commerce, group';


--
-- Name: teacher_profiles; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.teacher_profiles (
    id integer NOT NULL,
    user_id uuid,
    school_id integer,
    name text NOT NULL,
    email text NOT NULL,
    phone text,
    role text DEFAULT 'teacher'::text,
    created_at timestamp without time zone DEFAULT now()
);


ALTER TABLE public.teacher_profiles OWNER TO postgres;

--
-- Name: teacher_profiles_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public.teacher_profiles_id_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE public.teacher_profiles_id_seq OWNER TO postgres;

--
-- Name: teacher_profiles_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public.teacher_profiles_id_seq OWNED BY public.teacher_profiles.id;


--
-- Name: v_due_summary; Type: VIEW; Schema: public; Owner: postgres
--

CREATE VIEW public.v_due_summary AS
 WITH student_total AS (
         SELECT sfd.student_id,
            sfd.academic_year_id,
            COALESCE(sum(sfd.due_amount), (0)::numeric) AS total_due,
            count(
                CASE
                    WHEN (sfd.status = 'overdue'::text) THEN 1
                    ELSE NULL::integer
                END) AS overdue_months,
            count(
                CASE
                    WHEN (sfd.status = 'pending'::text) THEN 1
                    ELSE NULL::integer
                END) AS pending_months,
            count(
                CASE
                    WHEN (sfd.status = 'partial'::text) THEN 1
                    ELSE NULL::integer
                END) AS partial_months,
            count(
                CASE
                    WHEN (sfd.status = 'paid'::text) THEN 1
                    ELSE NULL::integer
                END) AS paid_months,
            min(sfd.due_date) AS earliest_due_date,
            COALESCE(sum(sfd.expected_amount), (0)::numeric) AS total_expected,
            COALESCE(sum(sfd.paid_amount), (0)::numeric) AS total_paid,
            COALESCE(sum(sfd.fine_amount), (0)::numeric) AS total_fine,
            COALESCE(sum(sfd.discount_amount), (0)::numeric) AS total_discount
           FROM public.student_fee_dues sfd
          GROUP BY sfd.student_id, sfd.academic_year_id
        ), advance_total AS (
         SELECT fp.student_id,
            COALESCE(sum(pa.amount), (0)::numeric) AS total_advance
           FROM (public.payment_allocations pa
             JOIN public.fee_payments fp ON ((fp.id = pa.payment_id)))
          WHERE (pa.allocation_type = ANY (ARRAY['advance'::text, 'advance_global'::text]))
          GROUP BY fp.student_id
        ), student_info AS (
         SELECT s.id AS student_id,
            s.student_id AS admission_no,
            s.name AS student_name,
            s.class_roll AS roll_no,
            s.class_id,
            s.section_id,
            s.father_name,
            s.mothers_contact AS phone,
            s.status AS student_status,
            c.name AS class_name,
            sec.name AS section_name
           FROM ((public.students s
             LEFT JOIN public.classes c ON ((c.id = s.class_id)))
             LEFT JOIN public.sections sec ON ((sec.id = s.section_id)))
          WHERE ((s.status)::text = 'active'::text)
        )
 SELECT si.student_id,
    si.admission_no,
    si.student_name,
    si.roll_no,
    si.class_id,
    si.class_name,
    si.section_id,
    si.section_name,
    si.father_name,
    si.phone,
    si.student_status,
    st.academic_year_id,
    COALESCE(st.total_expected, (0)::numeric) AS total_expected,
    COALESCE(st.total_paid, (0)::numeric) AS total_paid,
    COALESCE(st.total_due, (0)::numeric) AS total_due,
    COALESCE(st.total_fine, (0)::numeric) AS total_fine,
    COALESCE(st.total_discount, (0)::numeric) AS total_discount,
    COALESCE(st.paid_months, (0)::bigint) AS paid_months,
    COALESCE(st.partial_months, (0)::bigint) AS partial_months,
    COALESCE(st.pending_months, (0)::bigint) AS pending_months,
    COALESCE(st.overdue_months, (0)::bigint) AS overdue_months,
    st.earliest_due_date,
    COALESCE(adv.total_advance, (0)::numeric) AS total_advance,
    GREATEST((0)::numeric, (COALESCE(st.total_due, (0)::numeric) - COALESCE(adv.total_advance, (0)::numeric))) AS net_due,
        CASE
            WHEN (COALESCE(st.total_due, (0)::numeric) <= (0)::numeric) THEN '✅ Paid'::text
            WHEN (COALESCE(st.overdue_months, (0)::bigint) > 0) THEN '⚠️ Overdue'::text
            WHEN (COALESCE(st.partial_months, (0)::bigint) > 0) THEN '🟡 Partial'::text
            ELSE '🔴 Pending'::text
        END AS overall_status
   FROM ((student_info si
     LEFT JOIN student_total st ON ((st.student_id = si.student_id)))
     LEFT JOIN advance_total adv ON ((adv.student_id = si.student_id)))
  ORDER BY GREATEST((0)::numeric, (COALESCE(st.total_due, (0)::numeric) - COALESCE(adv.total_advance, (0)::numeric))) DESC;


ALTER VIEW public.v_due_summary OWNER TO postgres;

--
-- Name: v_fee_dashboard; Type: VIEW; Schema: public; Owner: postgres
--

CREATE VIEW public.v_fee_dashboard AS
 SELECT s.id AS student_id,
    s.name AS student_name,
    s.student_id AS student_number,
    c.name AS class_name,
    sec.name AS section_name,
    fi.month,
    fi.amount AS monthly_fee,
    COALESCE(( SELECT sum(fee_payments.amount) AS sum
           FROM public.fee_payments
          WHERE ((fee_payments.student_id = s.id) AND (fee_payments.is_advance = false) AND (EXTRACT(month FROM fee_payments.payment_date) = (fi.month)::numeric))), (0)::numeric) AS regular_paid,
    COALESCE(( SELECT sum(fee_payments.amount) AS sum
           FROM public.fee_payments
          WHERE ((fee_payments.student_id = s.id) AND (fee_payments.is_advance = true))), (0)::numeric) AS advance_paid,
    fi.due_amount,
    fi.status,
    fi.due_date,
        CASE
            WHEN ((COALESCE(( SELECT sum(fee_payments.amount) AS sum
               FROM public.fee_payments
              WHERE ((fee_payments.student_id = s.id) AND (fee_payments.is_advance = true))), (0)::numeric) > (0)::numeric) AND (COALESCE(( SELECT sum(fee_payments.amount) AS sum
               FROM public.fee_payments
              WHERE ((fee_payments.student_id = s.id) AND (fee_payments.is_advance = false) AND (EXTRACT(month FROM fee_payments.payment_date) = (fi.month)::numeric))), (0)::numeric) = (0)::numeric)) THEN '✅ Advance'::text
            WHEN ((fi.status)::text = 'paid'::text) THEN '✅ Paid'::text
            WHEN ((fi.status)::text = 'partial'::text) THEN '⚠️ Partial'::text
            ELSE '❌ Due'::text
        END AS status_label,
        CASE
            WHEN ((fi.due_date < CURRENT_DATE) AND (fi.due_amount > (0)::numeric)) THEN '⚠️ Overdue'::text
            ELSE 'Current'::text
        END AS overdue_status
   FROM (((public.fee_invoices fi
     JOIN public.students s ON ((s.id = fi.student_id)))
     JOIN public.classes c ON ((c.id = s.class_id)))
     LEFT JOIN public.sections sec ON ((sec.id = s.section_id)))
  WHERE (fi.month = (EXTRACT(month FROM CURRENT_DATE))::integer);


ALTER VIEW public.v_fee_dashboard OWNER TO postgres;

--
-- Name: v_fee_dashboard_stats; Type: VIEW; Schema: public; Owner: postgres
--

CREATE VIEW public.v_fee_dashboard_stats AS
 SELECT ( SELECT count(*) AS count
           FROM public.students
          WHERE ((students.status)::text = 'active'::text)) AS total_students,
    ( SELECT count(DISTINCT student_fee_dues.student_id) AS count
           FROM public.student_fee_dues
          WHERE (student_fee_dues.due_amount > (0)::numeric)) AS students_with_due,
    ( SELECT count(DISTINCT student_fee_dues.student_id) AS count
           FROM public.student_fee_dues
          WHERE (student_fee_dues.status = 'overdue'::text)) AS overdue_students,
    ( SELECT count(DISTINCT student_fee_dues.student_id) AS count
           FROM public.student_fee_dues
          WHERE ((student_fee_dues.status = 'paid'::text) AND (student_fee_dues.due_amount = (0)::numeric))) AS fully_paid_students,
    ( SELECT COALESCE(sum(student_fee_dues.due_amount), (0)::numeric) AS "coalesce"
           FROM public.student_fee_dues) AS total_due,
    ( SELECT COALESCE(sum(student_fee_dues.due_amount), (0)::numeric) AS "coalesce"
           FROM public.student_fee_dues
          WHERE (student_fee_dues.status = 'overdue'::text)) AS overdue_amount,
    ( SELECT COALESCE(sum(student_fee_dues.expected_amount), (0)::numeric) AS "coalesce"
           FROM public.student_fee_dues) AS total_expected,
    ( SELECT COALESCE(sum(student_fee_dues.paid_amount), (0)::numeric) AS "coalesce"
           FROM public.student_fee_dues) AS total_paid,
    ( SELECT count(*) AS count
           FROM public.student_fee_dues
          WHERE (student_fee_dues.month = to_char((CURRENT_DATE)::timestamp with time zone, 'YYYY-MM'::text))) AS current_month_invoices,
    ( SELECT COALESCE(sum(student_fee_dues.due_amount), (0)::numeric) AS "coalesce"
           FROM public.student_fee_dues
          WHERE (student_fee_dues.month = to_char((CURRENT_DATE)::timestamp with time zone, 'YYYY-MM'::text))) AS current_month_due;


ALTER VIEW public.v_fee_dashboard_stats OWNER TO postgres;

--
-- Name: v_invoice_dashboard; Type: VIEW; Schema: public; Owner: postgres
--

CREATE VIEW public.v_invoice_dashboard AS
 SELECT fi.id AS invoice_id,
    s.id AS student_id,
    s.name AS student_name,
    s.student_id AS student_number,
    c.name AS class_name,
    sec.name AS section_name,
    fi.month,
    to_char((to_date((fi.month)::text, 'MM'::text))::timestamp with time zone, 'Month'::text) AS month_name,
    fi.amount AS total_fee,
    fi.paid_amount,
    fi.due_amount,
    fi.status,
    fi.due_date,
    fi.created_at,
    fi.updated_at,
        CASE
            WHEN ((fi.due_date < CURRENT_DATE) AND ((fi.status)::text <> 'paid'::text)) THEN 'overdue'::text
            ELSE 'current'::text
        END AS overdue_status,
        CASE
            WHEN ((fi.due_date < CURRENT_DATE) AND ((fi.status)::text <> 'paid'::text)) THEN (CURRENT_DATE - fi.due_date)
            ELSE 0
        END AS days_overdue
   FROM (((public.fee_invoices fi
     JOIN public.students s ON ((s.id = fi.student_id)))
     LEFT JOIN public.classes c ON ((c.id = s.class_id)))
     LEFT JOIN public.sections sec ON ((sec.id = s.section_id)))
  WHERE (fi.month = (EXTRACT(month FROM CURRENT_DATE))::integer);


ALTER VIEW public.v_invoice_dashboard OWNER TO postgres;

--
-- Name: v_monthly_invoice; Type: VIEW; Schema: public; Owner: postgres
--

CREATE VIEW public.v_monthly_invoice AS
 SELECT s.id AS student_id,
    s.student_id AS admission_no,
    s.name AS student_name,
    s.class_roll AS roll_no,
    c.id AS class_id,
    c.name AS class_name,
    sec.id AS section_id,
    sec.name AS section_name,
    sdf.month,
    sdf.category_id,
    fc.name AS category_name,
    sdf.expected_amount AS total_fee,
    sdf.paid_amount AS paid,
    sdf.due_amount AS due,
    sdf.fine_amount AS fine,
    sdf.discount_amount AS discount,
    sdf.status,
    sdf.due_date,
    sdf.is_advance,
        CASE
            WHEN ((sdf.due_date < CURRENT_DATE) AND (sdf.due_amount > (0)::numeric)) THEN (CURRENT_DATE - sdf.due_date)
            ELSE 0
        END AS days_overdue,
    to_char((to_date(sdf.month, 'YYYY-MM'::text))::timestamp with time zone, 'Month YYYY'::text) AS month_name
   FROM ((((public.student_fee_dues sdf
     JOIN public.students s ON ((s.id = sdf.student_id)))
     LEFT JOIN public.classes c ON ((c.id = s.class_id)))
     LEFT JOIN public.sections sec ON ((sec.id = s.section_id)))
     LEFT JOIN public.fee_categories fc ON ((fc.id = sdf.category_id)))
  WHERE ((s.status)::text = 'active'::text)
  ORDER BY sdf.month DESC, s.name;


ALTER VIEW public.v_monthly_invoice OWNER TO postgres;

--
-- Name: v_payment_allocation_details; Type: VIEW; Schema: public; Owner: postgres
--

CREATE VIEW public.v_payment_allocation_details AS
 SELECT pa.id,
    pa.payment_id,
    pa.category_id,
    fc.name AS category_name,
    fc.frequency,
    pa.amount,
    pa.month,
    pa.allocation_type,
    COALESCE(public.get_month_range(pa.category_id, pa.payment_id), public.format_month_display(pa.month), '—'::text) AS month_display
   FROM (public.payment_allocations pa
     LEFT JOIN public.fee_categories fc ON ((fc.id = pa.category_id)));


ALTER VIEW public.v_payment_allocation_details OWNER TO postgres;

--
-- Name: v_payment_receipt; Type: VIEW; Schema: public; Owner: postgres
--

CREATE VIEW public.v_payment_receipt AS
 SELECT fp.receipt_no,
    fp.payment_date,
    fp.student_id,
    s.name AS student_name,
    s.student_id AS admission_no,
    c.name AS class_name,
    sec.name AS section_name,
    fp.amount AS paid_amount,
    fp.discount_amount,
    fp.fine_amount,
    ((fp.amount - fp.discount_amount) + fp.fine_amount) AS net_amount,
    fc.name AS category_name,
    fc.frequency,
    pa.month,
    pa.amount AS allocated_amount,
    pa.allocation_type,
        CASE
            WHEN (pa.month IS NULL) THEN 'Advance Payment'::text
            ELSE to_char((to_date((pa.month || '-01'::text), 'YYYY-MM-DD'::text))::timestamp with time zone, 'Month YYYY'::text)
        END AS month_display
   FROM (((((public.fee_payments fp
     LEFT JOIN public.payment_allocations pa ON ((pa.payment_id = fp.id)))
     LEFT JOIN public.fee_categories fc ON ((fc.id = pa.category_id)))
     LEFT JOIN public.students s ON ((s.id = fp.student_id)))
     LEFT JOIN public.classes c ON ((c.id = s.class_id)))
     LEFT JOIN public.sections sec ON ((sec.id = s.section_id)))
  ORDER BY fp.receipt_no, pa.month;


ALTER VIEW public.v_payment_receipt OWNER TO postgres;

--
-- Name: v_staff_salaries; Type: VIEW; Schema: public; Owner: postgres
--

CREATE VIEW public.v_staff_salaries AS
 SELECT st.id AS staff_id,
    st.name AS staff_name,
    st.employee_id,
    st.designation,
    st.photo_url,
    st.status,
    sal.id AS salary_id,
    sal.salary_category_id,
    cat.name AS category_name,
    COALESCE(sal.basic, (0)::numeric) AS basic,
    COALESCE(sal.hra, (0)::numeric) AS hra,
    COALESCE(sal.da, (0)::numeric) AS da,
    COALESCE(sal.allowances, (0)::numeric) AS allowances,
    COALESCE(sal.personal_allowance, (0)::numeric) AS personal_allowance,
    COALESCE(sal.special_allowance, (0)::numeric) AS special_allowance,
    COALESCE(sal.other_deductions, (0)::numeric) AS other_deductions,
    ((((((COALESCE(sal.basic, (0)::numeric) + COALESCE(sal.hra, (0)::numeric)) + COALESCE(sal.da, (0)::numeric)) + COALESCE(sal.allowances, (0)::numeric)) + COALESCE(sal.personal_allowance, (0)::numeric)) + COALESCE(sal.special_allowance, (0)::numeric)) - COALESCE(sal.other_deductions, (0)::numeric)) AS total_salary,
    sal.effective_from,
    sal.is_current,
    sal.version
   FROM ((public.staff st
     LEFT JOIN public.staff_salaries sal ON (((st.id = sal.staff_id) AND (sal.is_current = true))))
     LEFT JOIN public.salary_categories cat ON ((sal.salary_category_id = cat.id)));


ALTER VIEW public.v_staff_salaries OWNER TO postgres;

--
-- Name: v_student_advance_balance; Type: VIEW; Schema: public; Owner: postgres
--

CREATE VIEW public.v_student_advance_balance AS
 SELECT s.id AS student_id,
    s.name AS student_name,
    s.student_id AS student_number,
    c.name AS class_name,
    COALESCE(( SELECT sum(fee_payments.amount) AS sum
           FROM public.fee_payments
          WHERE ((fee_payments.student_id = s.id) AND (fee_payments.is_advance = true))), (0)::numeric) AS total_advance_paid,
    COALESCE(( SELECT sum(fee_payments.amount) AS sum
           FROM public.fee_payments
          WHERE ((fee_payments.student_id = s.id) AND (fee_payments.is_advance = false))), (0)::numeric) AS total_regular_paid,
    COALESCE(( SELECT sum(fee_invoices.amount) AS sum
           FROM public.fee_invoices
          WHERE ((fee_invoices.student_id = s.id) AND (fee_invoices.month = (EXTRACT(month FROM CURRENT_DATE))::integer))), (0)::numeric) AS current_month_fee,
    (COALESCE(( SELECT sum(fee_payments.amount) AS sum
           FROM public.fee_payments
          WHERE ((fee_payments.student_id = s.id) AND (fee_payments.is_advance = true))), (0)::numeric) - COALESCE(( SELECT sum(fee_invoices.amount) AS sum
           FROM public.fee_invoices
          WHERE ((fee_invoices.student_id = s.id) AND (fee_invoices.month = (EXTRACT(month FROM CURRENT_DATE))::integer))), (0)::numeric)) AS advance_balance
   FROM (public.students s
     LEFT JOIN public.classes c ON ((c.id = s.class_id)))
  WHERE (((s.status)::text = 'active'::text) AND (COALESCE(( SELECT sum(fee_payments.amount) AS sum
           FROM public.fee_payments
          WHERE ((fee_payments.student_id = s.id) AND (fee_payments.is_advance = true))), (0)::numeric) > (0)::numeric))
  ORDER BY (COALESCE(( SELECT sum(fee_payments.amount) AS sum
           FROM public.fee_payments
          WHERE ((fee_payments.student_id = s.id) AND (fee_payments.is_advance = true))), (0)::numeric) - COALESCE(( SELECT sum(fee_invoices.amount) AS sum
           FROM public.fee_invoices
          WHERE ((fee_invoices.student_id = s.id) AND (fee_invoices.month = (EXTRACT(month FROM CURRENT_DATE))::integer))), (0)::numeric)) DESC;


ALTER VIEW public.v_student_advance_balance OWNER TO postgres;

--
-- Name: v_student_due_summary; Type: VIEW; Schema: public; Owner: postgres
--

CREATE VIEW public.v_student_due_summary AS
 WITH student_total AS (
         SELECT sfd.student_id,
            COALESCE(sum(sfd.due_amount), (0)::numeric) AS total_due,
            count(
                CASE
                    WHEN (sfd.status = 'overdue'::text) THEN 1
                    ELSE NULL::integer
                END) AS overdue_count,
            count(
                CASE
                    WHEN (sfd.status = 'pending'::text) THEN 1
                    ELSE NULL::integer
                END) AS pending_count,
            count(
                CASE
                    WHEN (sfd.status = 'partial'::text) THEN 1
                    ELSE NULL::integer
                END) AS partial_count,
            min(sfd.due_date) AS earliest_due_date
           FROM public.student_fee_dues sfd
          GROUP BY sfd.student_id
        ), advance_total AS (
         SELECT fp.student_id,
            COALESCE(sum(pa.amount), (0)::numeric) AS total_advance
           FROM (public.payment_allocations pa
             JOIN public.fee_payments fp ON ((fp.id = pa.payment_id)))
          WHERE (pa.allocation_type = ANY (ARRAY['advance'::text, 'advance_global'::text]))
          GROUP BY fp.student_id
        )
 SELECT s.id AS student_id,
    s.student_id AS admission_no,
    s.name AS student_name,
    c.name AS class_name,
    sec.name AS section_name,
    COALESCE(st.total_due, (0)::numeric) AS total_due,
    COALESCE(adv.total_advance, (0)::numeric) AS total_advance,
    GREATEST((0)::numeric, (COALESCE(st.total_due, (0)::numeric) - COALESCE(adv.total_advance, (0)::numeric))) AS net_due,
    COALESCE(st.overdue_count, (0)::bigint) AS overdue_count,
    COALESCE(st.pending_count, (0)::bigint) AS pending_count,
    COALESCE(st.partial_count, (0)::bigint) AS partial_count,
    st.earliest_due_date,
        CASE
            WHEN (COALESCE(st.total_due, (0)::numeric) <= (0)::numeric) THEN '✅ Paid'::text
            WHEN (COALESCE(st.overdue_count, (0)::bigint) > 0) THEN '⚠️ Overdue'::text
            WHEN (COALESCE(st.partial_count, (0)::bigint) > 0) THEN '🟡 Partial'::text
            ELSE '🔴 Pending'::text
        END AS due_status
   FROM ((((public.students s
     LEFT JOIN public.classes c ON ((c.id = s.class_id)))
     LEFT JOIN public.sections sec ON ((sec.id = s.section_id)))
     LEFT JOIN student_total st ON ((st.student_id = s.id)))
     LEFT JOIN advance_total adv ON ((adv.student_id = s.id)))
  WHERE ((s.status)::text = 'active'::text)
  ORDER BY GREATEST((0)::numeric, (COALESCE(st.total_due, (0)::numeric) - COALESCE(adv.total_advance, (0)::numeric))) DESC;


ALTER VIEW public.v_student_due_summary OWNER TO postgres;

--
-- Name: v_student_due_with_carry_forward; Type: VIEW; Schema: public; Owner: postgres
--

CREATE VIEW public.v_student_due_with_carry_forward AS
 SELECT s.id AS student_id,
    s.name AS student_name,
    s.student_id AS admission_no,
    c.name AS class_name,
    sec.name AS section_name,
    ay.year_name AS academic_year,
    COALESCE(( SELECT sum(ft.due_amount) AS sum
           FROM public.fee_transactions ft
          WHERE ((ft.student_id = s.id) AND ((ft.status)::text <> 'cancelled'::text))), (0)::numeric) AS current_due,
    COALESCE(( SELECT sum(fi.due_amount) AS sum
           FROM public.fee_invoices fi
          WHERE ((fi.student_id = s.id) AND (fi.month = 0))), (0)::numeric) AS carried_forward_due,
    (COALESCE(( SELECT sum(ft.due_amount) AS sum
           FROM public.fee_transactions ft
          WHERE ((ft.student_id = s.id) AND ((ft.status)::text <> 'cancelled'::text))), (0)::numeric) + COALESCE(( SELECT sum(fi.due_amount) AS sum
           FROM public.fee_invoices fi
          WHERE ((fi.student_id = s.id) AND (fi.month = 0))), (0)::numeric)) AS total_due
   FROM (((public.students s
     LEFT JOIN public.classes c ON ((c.id = s.class_id)))
     LEFT JOIN public.sections sec ON ((sec.id = s.section_id)))
     LEFT JOIN public.academic_years ay ON ((ay.id = s.academic_year_id)))
  WHERE ((s.status)::text = 'active'::text)
  ORDER BY (COALESCE(( SELECT sum(ft.due_amount) AS sum
           FROM public.fee_transactions ft
          WHERE ((ft.student_id = s.id) AND ((ft.status)::text <> 'cancelled'::text))), (0)::numeric) + COALESCE(( SELECT sum(fi.due_amount) AS sum
           FROM public.fee_invoices fi
          WHERE ((fi.student_id = s.id) AND (fi.month = 0))), (0)::numeric)) DESC;


ALTER VIEW public.v_student_due_with_carry_forward OWNER TO postgres;

--
-- Name: vouchers; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.vouchers (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    voucher_no character varying(50) NOT NULL,
    voucher_type character varying(20) NOT NULL,
    voucher_date date DEFAULT CURRENT_DATE NOT NULL,
    financial_account_id uuid,
    total_amount numeric(12,2) DEFAULT 0.00 NOT NULL,
    paid_to_received_from character varying(255),
    reference_no character varying(100),
    narration text,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now(),
    CONSTRAINT vouchers_voucher_type_check CHECK (((voucher_type)::text = ANY ((ARRAY['receipt'::character varying, 'payment'::character varying, 'journal'::character varying, 'transfer'::character varying])::text[])))
);


ALTER TABLE public.vouchers OWNER TO postgres;

--
-- Name: year_rollover_log; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.year_rollover_log (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    source_year_id uuid,
    target_year_id uuid,
    step character varying(50) NOT NULL,
    status character varying(20) DEFAULT 'pending'::character varying,
    detail jsonb,
    executed_at timestamp with time zone DEFAULT now(),
    executed_by uuid,
    CONSTRAINT year_rollover_log_status_check CHECK (((status)::text = ANY ((ARRAY['pending'::character varying, 'running'::character varying, 'completed'::character varying, 'failed'::character varying])::text[])))
);


ALTER TABLE public.year_rollover_log OWNER TO postgres;

--
-- Name: school_settings id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.school_settings ALTER COLUMN id SET DEFAULT nextval('public.school_settings_id_seq'::regclass);


--
-- Name: teacher_profiles id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.teacher_profiles ALTER COLUMN id SET DEFAULT nextval('public.teacher_profiles_id_seq'::regclass);


--
-- Data for Name: academic_years; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.academic_years (id, year_name, name, start_date, end_date, is_active, is_current, created_at) FROM stdin;
df0d6715-a9cf-402f-976d-267bb2d280e1	2027	2027	2027-01-01	2027-12-31	t	t	2026-10-02 13:09:56.399671+00
\.


--
-- Data for Name: account_credentials; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.account_credentials (id, user_id, email, password, full_name, role, entity_type, entity_id, created_at, updated_at, is_downloaded, last_downloaded_at, download_count) FROM stdin;
\.


--
-- Data for Name: address_districts; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.address_districts (id, name, created_at) FROM stdin;
\.


--
-- Data for Name: address_police_stations; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.address_police_stations (id, name, created_at) FROM stdin;
\.


--
-- Data for Name: address_post_offices; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.address_post_offices (id, name, created_at) FROM stdin;
\.


--
-- Data for Name: address_villages; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.address_villages (id, name, created_at) FROM stdin;
\.


--
-- Data for Name: advance_installments; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.advance_installments (id, advance_id, month, year, amount, status, paid_at, created_at) FROM stdin;
\.


--
-- Data for Name: advance_payments; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.advance_payments (id, student_id, amount, remaining_balance, created_at, updated_at) FROM stdin;
\.


--
-- Data for Name: attendance_holidays; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.attendance_holidays (id, title, holiday_date, type, description, created_at, is_optional) FROM stdin;
\.


--
-- Data for Name: attendance_settings; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.attendance_settings (id, is_friday_off, is_saturday_off, updated_at, school_start_time, late_after, half_day_after, school_end_time, sms_notification_enabled) FROM stdin;
\.


--
-- Data for Name: audit_logs; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.audit_logs (id, entity_type, entity_id, action, old_data, new_data, created_by, created_at) FROM stdin;
\.


--
-- Data for Name: certificate_templates; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.certificate_templates (id, name, template_type, header_html, body_html, footer_html, signature_settings, is_active, created_at, paper_size, orientation, font_title, font_body, font_signature, font_size, line_height, text_align, border_style, border_width, border_color, background_color, watermark_type, watermark_text, watermark_opacity, watermark_rotation, watermark_scale, school_logo_url, show_header, show_footer, margins, padding, signatures, custom_css, updated_at) FROM stdin;
d595cd4c-925c-442b-98f4-c6e2b863e285	Transfer Certificate	transfer_certificate	<div style="text-align: center; padding: 20px 20px 15px 20px; border-bottom: 2px solid #1e293b;">\n  <div style="display: flex; justify-content: center; align-items: center; gap: 15px; margin-bottom: 8px;">\n    <div style="width: 60px; height: 60px; border-radius: 50%; border: 3px solid #0f172a; background: linear-gradient(135deg, #f8fafc, #e2e8f0); display: flex; align-items: center; justify-content: center; flex-shrink: 0;">\n      <span style="font-size: 28px; font-weight: 900; color: #0f172a;">📋</span>\n    </div>\n    <div style="text-align: center;">\n      <h1 style="font-size: 22px; font-weight: 800; color: #0f172a; margin: 0; letter-spacing: 1px; font-family: 'Times New Roman', serif; text-transform: uppercase;">{{school_name}}</h1>\n      <p style="font-size: 13px; color: #475569; margin: 2px 0; font-family: 'Times New Roman', serif;">{{school_address}}</p>\n      <p style="font-size: 12px; color: #64748b; margin: 0; font-family: 'Times New Roman', serif;">📧 {{school_email}} | 📞 {{school_phone}}</p>\n    </div>\n  </div>\n  <div style="display: inline-block; background: #0f172a; color: #ffffff; padding: 4px 35px; font-size: 18px; font-weight: 700; border-radius: 2px; font-family: 'Times New Roman', serif; letter-spacing: 3px; margin-top: 6px;">\n    Transfer Certificate\n  </div>\n</div>	<div style="font-family: 'Times New Roman', serif; padding: 25px 20px; line-height: 2.2; color: #1e293b;">\n  <p style="text-indent: 40px; font-size: 15px; margin: 8px 0; text-align: justify;">\n    It is hereby certified that <strong style="font-size: 17px; color: #1e3a8a;">{{student_name}}</strong>, \n    ID No. <strong>{{student_id}}</strong>, son of <strong>{{father_name}}</strong> and <strong>{{mother_name}}</strong>, \n    resident of <strong>{{address}}</strong>, was a student of Class <strong>{{class_name}}</strong> in this institution. \n    According to the admission register, his date of birth is <strong>{{dob}}</strong>. \n    He has cleared all dues and left the institution after completing his studies.\n  </p>\n\n  <p style="text-indent: 40px; font-size: 15px; margin: 8px 0; text-align: justify;">\n    He is a Bangladeshi by birth. To the best of my knowledge, he has not been\n    involved in any anti-state activities.\n  </p>\n\n  <p style="text-indent: 40px; font-size: 15px; margin: 8px 0; text-align: justify;">\n    I wish him a bright future and all-round well-being, as he possesses moral\n    character.\n  </p>\n</div>	<div style="margin-top: 20px; padding-top: 15px; border-top: 2px dashed #cbd5e1; display: flex; justify-content: flex-end; padding-right: 20px;">\n  <div style="text-align: center; min-width: 200px;">\n    <div style="border-bottom: 2px solid #1e293b; width: 180px; margin: 0 auto 6px auto; height: 35px;"></div>\n    <p style="font-size: 13px; font-weight: 600; color: #0f172a; margin: 0;">Principal's Signature</p>\n  </div>\n</div>	{"date": true, "seal": true, "teacher_signature": true, "principal_signature": true}	t	2026-08-08 18:16:03.874861	A4	landscape	Cinzel	Inter	Alex Brush	16px	1.6	center	golden	12px	#d4af37	#ffffff	text	OFFICIAL DIPLOMA	0.08	-25	1.00	\N	t	t	{"top": "20mm", "left": "20mm", "right": "20mm", "bottom": "20mm"}	{"top": "15mm", "left": "15mm", "right": "15mm", "bottom": "15mm"}	[]	\N	2026-08-08 18:16:03.874861
f9920f93-65b3-4efa-b70b-b35f9978f189	Testimonial	testimonial	<div style="text-align: center; padding: 20px 20px 15px 20px; border-bottom: 2px solid #1e293b;">\n  <div style="display: flex; justify-content: center; align-items: center; gap: 15px; margin-bottom: 8px;">\n    <div style="width: 60px; height: 60px; border-radius: 50%; border: 3px solid #1e3a8a; background: linear-gradient(135deg, #eff6ff, #dbeafe); display: flex; align-items: center; justify-content: center; flex-shrink: 0;">\n      <span style="font-size: 28px; font-weight: 900; color: #1e3a8a;">🏫</span>\n    </div>\n    <div style="text-align: center;">\n      <h1 style="font-size: 22px; font-weight: 800; color: #0f172a; margin: 0; letter-spacing: 1px; font-family: 'Times New Roman', serif; text-transform: uppercase;">{{school_name}}</h1>\n      <p style="font-size: 13px; color: #475569; margin: 2px 0; font-family: 'Times New Roman', serif;">{{school_address}}</p>\n      <p style="font-size: 12px; color: #64748b; margin: 0; font-family: 'Times New Roman', serif;">📧 {{school_email}} | 📞 {{school_phone}}</p>\n    </div>\n  </div>\n  <div style="display: inline-block; background: #1e3a8a; color: #ffffff; padding: 4px 35px; font-size: 18px; font-weight: 700; border-radius: 2px; font-family: 'Times New Roman', serif; letter-spacing: 3px; margin-top: 6px;">\n    Testimonial\n  </div>\n</div>	<div style="font-family: 'Times New Roman', serif; padding: 25px 20px; line-height: 2.2; color: #1e293b;">\n  <div style="display: flex; justify-content: space-between; font-size: 14px; margin-bottom: 15px; padding: 10px 15px; background: #f8fafc; border-radius: 4px; border-left: 3px solid #1e3a8a;">\n    <span><strong>Serial No.</strong> {{serial_no}}</span>\n    <span><strong>Date :</strong> {{date}}</span>\n  </div>\n\n  <p style="text-indent: 40px; font-size: 15px; margin: 8px 0; text-align: justify;">\n    It is hereby certified that <strong style="font-size: 17px; color: #1e3a8a;">{{student_name}}</strong>,\n    was a student of Class <strong>{{class_name}}</strong> of this institution. \n    In the year <strong>{{exam_year}}</strong>, he appeared in the examination from this institution\n    and passed with distinction, obtaining Letter Grade <strong>{{grade}}</strong> and GPA <strong>{{gpa}}</strong>. \n    His Roll Number is <strong>{{roll_no}}</strong> and his date of birth is <strong>{{dob}}</strong>.\n  </p>\n\n  <p style="text-indent: 40px; font-size: 15px; margin: 8px 0; text-align: justify;">\n    He is a Bangladeshi by birth. To the best of my knowledge, he has not been\n    involved in any anti-state activities.\n  </p>\n\n  <p style="text-indent: 40px; font-size: 15px; margin: 8px 0; text-align: justify;">\n    I wish him a bright future and all-round well-being, as he possesses moral\n    character.\n  </p>\n</div>	<div style="margin-top: 20px; padding-top: 15px; border-top: 2px dashed #cbd5e1; display: flex; justify-content: flex-end; padding-right: 20px;">\n  <div style="text-align: center; min-width: 200px;">\n    <div style="border-bottom: 2px solid #1e293b; width: 180px; margin: 0 auto 6px auto; height: 35px;"></div>\n    <p style="font-size: 13px; font-weight: 600; color: #0f172a; margin: 0;">Principal's Signature</p>\n  </div>\n</div>	{"date": true, "seal": true, "teacher_signature": true, "principal_signature": true}	t	2026-08-08 18:15:08.400421	A4	landscape	Cinzel	Inter	Alex Brush	16px	1.6	center	golden	12px	#d4af37	#ffffff	text	OFFICIAL DIPLOMA	0.08	-25	1.00	\N	t	t	{"top": "20mm", "left": "20mm", "right": "20mm", "bottom": "20mm"}	{"top": "15mm", "left": "15mm", "right": "15mm", "bottom": "15mm"}	[]	\N	2026-08-08 18:16:19.704642
bfe21b6f-6f3f-427d-9202-64f474183537	Certificate	certificate	<div style="text-align: center; padding: 20px 20px 15px 20px; border-bottom: 2px solid #1e293b;">\n  <div style="display: flex; justify-content: center; align-items: center; gap: 15px; margin-bottom: 8px;">\n    <div style="width: 60px; height: 60px; border-radius: 50%; border: 3px solid #b8860b; background: linear-gradient(135deg, #fefce8, #fef3c7); display: flex; align-items: center; justify-content: center; flex-shrink: 0;">\n      <span style="font-size: 28px; font-weight: 900; color: #b8860b;">🎓</span>\n    </div>\n    <div style="text-align: center;">\n      <h1 style="font-size: 22px; font-weight: 800; color: #0f172a; margin: 0; letter-spacing: 1px; font-family: 'Times New Roman', serif; text-transform: uppercase;">{{school_name}}</h1>\n      <p style="font-size: 13px; color: #475569; margin: 2px 0; font-family: 'Times New Roman', serif;">{{school_address}}</p>\n      <p style="font-size: 12px; color: #64748b; margin: 0; font-family: 'Times New Roman', serif;">📧 {{school_email}} | 📞 {{school_phone}}</p>\n    </div>\n  </div>\n  <div style="display: inline-block; background: #b8860b; color: #ffffff; padding: 4px 35px; font-size: 18px; font-weight: 700; border-radius: 2px; font-family: 'Times New Roman', serif; letter-spacing: 3px; margin-top: 6px;">\n    Certificate\n  </div>\n  <p style="font-size: 14px; font-weight: 600; color: #1e293b; margin: 6px 0 0 0; font-family: 'Times New Roman', serif;">Examination - {{exam_year}}</p>\n</div>	<div style="font-family: 'Times New Roman', serif; padding: 25px 20px; line-height: 2.2; color: #1e293b;">\n  <p style="text-indent: 40px; font-size: 15px; margin: 8px 0; text-align: justify;">\n    This is certified that <strong style="font-size: 17px; color: #1e3a8a;">{{student_name}}</strong> \n    class <strong>{{class_name}}</strong> section <strong>{{section_name}}</strong>. \n    Roll no <strong>{{roll_no}}</strong>. Date of birth <strong>{{dob}}</strong>, \n    Gender <strong>{{gender}}</strong>, Religion <strong>{{religion}}</strong>, \n    Blood Group <strong>{{blood_group}}</strong>. Registration no <strong>{{reg_no}}</strong>. \n    Son/Daughter of <strong>{{father_name}}</strong>. Address <strong>{{address}}</strong>.\n  </p>\n\n  <p style="text-indent: 40px; font-size: 15px; margin: 8px 0; text-align: justify;">\n    He/She is successfully completed the examination of <strong>{{passed_class}}</strong>.\n  </p>\n</div>	<div style="margin-top: 20px; padding-top: 15px; border-top: 2px dashed #cbd5e1; display: flex; justify-content: space-around; align-items: flex-end; gap: 10px; flex-wrap: wrap;">\n  <div style="text-align: center; min-width: 120px;">\n    <div style="border-bottom: 2px solid #1e293b; width: 140px; margin: 0 auto 6px auto; height: 35px;"></div>\n    <p style="font-size: 12px; font-weight: 600; color: #0f172a; margin: 0;">Anamul Haque</p>\n    <p style="font-size: 10px; color: #64748b; margin: 0;">Signature</p>\n  </div>\n  <div style="text-align: center; min-width: 120px;">\n    <div style="border-bottom: 2px solid #1e293b; width: 140px; margin: 0 auto 6px auto; height: 35px;"></div>\n    <p style="font-size: 12px; font-weight: 600; color: #0f172a; margin: 0;">Md. Sharif Uddin</p>\n    <p style="font-size: 10px; color: #64748b; margin: 0;">Signature</p>\n  </div>\n  <div style="text-align: center; min-width: 120px;">\n    <div style="border-bottom: 2px solid #1e293b; width: 140px; margin: 0 auto 6px auto; height: 35px;"></div>\n    <p style="font-size: 12px; font-weight: 600; color: #0f172a; margin: 0;">A. B. M. Younus Khan</p>\n    <p style="font-size: 10px; color: #64748b; margin: 0;">Signature</p>\n  </div>\n</div>	{"date": true, "seal": true, "teacher_signature": true, "principal_signature": true}	t	2026-08-08 18:17:40.811207	A4	landscape	Cinzel	Inter	Alex Brush	16px	1.6	center	golden	12px	#d4af37	#ffffff	text	OFFICIAL DIPLOMA	0.08	-25	1.00	\N	t	t	{"top": "20mm", "left": "20mm", "right": "20mm", "bottom": "20mm"}	{"top": "15mm", "left": "15mm", "right": "15mm", "bottom": "15mm"}	[]	\N	2026-08-08 18:17:40.811207
\.


--
-- Data for Name: chart_of_accounts; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.chart_of_accounts (id, code, name, account_type, parent_id, is_active, created_at) FROM stdin;
\.


--
-- Data for Name: classes; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.classes (id, organization_id, name, numeric_order, created_at) FROM stdin;
050ecbc4-9b09-4cec-a926-e405dd8cec42	\N	Play	0	2026-12-21 17:41:27.469768+00
0c7d468d-10ff-4e26-ad44-225455e18933	\N	Nursery	1	2026-12-21 17:42:26.719109+00
ab577941-cb89-4c24-80cb-fd9ae90fceaf	\N	KG	2	2026-12-21 17:42:51.893304+00
294102be-d5dd-430f-b4e5-8b38839f72f2	\N	1 (One)	3	2026-12-21 17:43:20.784007+00
9f2c04d6-b6c4-4621-b371-0698bd8d8a44	\N	2 (Two)	4	2026-12-21 17:44:29.13707+00
a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	\N	3 (Three)	5	2026-12-21 17:46:06.328728+00
f00b9768-b72a-49a1-89cf-3813e5ca2a4d	\N	4 (Four)	6	2026-12-21 17:50:45.122168+00
1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	\N	5 (Five)	7	2026-12-21 17:51:24.282717+00
\.


--
-- Data for Name: compiled_results; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.compiled_results (id, student_id, term_id, academic_year_id, total_marks_obtained, total_full_marks, percentage, gpa, letter_grade, class_rank, section_rank, result_status, is_published, published_at, failed_subjects, has_failed_compulsory, merit_position, created_at, updated_at) FROM stdin;
\.


--
-- Data for Name: download_items; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.download_items (id, title, subtitle, icon_name, icon_color, card_bg, card_border, button_bg, file_url, display_order, is_active, created_at, updated_at) FROM stdin;
\.


--
-- Data for Name: exam_settings_new; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.exam_settings_new (id, academic_year_id, setting_key, setting_value, description, updated_by, updated_at) FROM stdin;
\.


--
-- Data for Name: exam_subjects; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.exam_subjects (id, term_id, class_id, section_id, subject_id, subject_type, full_marks, pass_marks, order_index, created_at) FROM stdin;
\.


--
-- Data for Name: exam_terms; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.exam_terms (id, academic_year_id, name, term_code, weightage_percentage, start_date, end_date, status, result_status, created_at, updated_at) FROM stdin;
\.


--
-- Data for Name: expense_heads; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.expense_heads (id, organization_id, name, type, description, created_at, code, is_active) FROM stdin;
\.


--
-- Data for Name: fee_assignment_history; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fee_assignment_history (id, assignment_id, student_id, action, old_structure_id, new_structure_id, old_effective_from, new_effective_from, old_effective_to, new_effective_to, old_is_active, new_is_active, changes, changed_by, changed_at, reason) FROM stdin;
\.


--
-- Data for Name: fee_categories; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fee_categories (id, name, description, amount, is_active, created_at, frequency, custom_schedule, created_date, due_day, grace_days, fine_rule_id, academic_year_id) FROM stdin;
7dcf0a4a-3f1b-419d-9e3a-d101d8876b95	Tuition Fee	\N	500.00	t	2026-10-20 16:46:54.899566+00	monthly	\N	2026-07-01	15	0	\N	df0d6715-a9cf-402f-976d-267bb2d280e1
4a231997-4c65-43a3-9684-5e3246be890e	Electricity Bill	\N	100.00	t	2026-10-20 16:46:54.899566+00	yearly	\N	2026-07-01	15	0	\N	df0d6715-a9cf-402f-976d-267bb2d280e1
617c91c4-1f8e-4173-87bd-14d2a70115b2	Syllabus	\N	50.00	t	2026-10-20 16:46:54.899566+00	yearly	\N	2026-07-01	15	0	\N	df0d6715-a9cf-402f-976d-267bb2d280e1
0f56f05f-d536-4787-8902-8099dd8b2e91	Scholarship Registration fee	\N	500.00	t	2026-10-20 16:46:54.899566+00	one_time	\N	2026-09-04	15	0	\N	df0d6715-a9cf-402f-976d-267bb2d280e1
de5a01cd-6fe6-447c-a3df-e9f3da7986f8	Sports Fee	For Sports & Cultural Programee	100.00	t	2026-10-20 16:46:54.899566+00	one_time	\N	2026-09-05	15	0	\N	df0d6715-a9cf-402f-976d-267bb2d280e1
4dcdf50c-f13a-483c-95dd-8d16c8482a12	Exam Fee - Monthly	\N	50.00	t	2026-10-20 16:46:54.899566+00	custom	{"show": true, "type": "exam_fee", "months": [2, 3, 5, 6, 8, 9], "total_amount": 300, "amount_per_month": 50}	2026-07-01	15	0	\N	df0d6715-a9cf-402f-976d-267bb2d280e1
ddd85ce1-24e8-432f-bd33-c6b8113eab2f	Exam Fee - Semester	\N	70.00	t	2026-10-20 16:46:54.899566+00	custom	{"show": true, "type": "exam_fee", "months": [4, 7, 10, 12], "total_amount": 280, "amount_per_month": 70}	2026-07-01	15	0	\N	df0d6715-a9cf-402f-976d-267bb2d280e1
a4bbcb0a-ee1d-4c6d-b789-412515c57dc8	Admission Fee	\N	500.00	t	2026-10-20 16:46:54.899566+00	one_time	\N	2026-07-01	15	0	\N	df0d6715-a9cf-402f-976d-267bb2d280e1
\.


--
-- Data for Name: fee_discounts; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fee_discounts (id, name, type, value, applicable_on, is_active, created_at, applicable_categories, scope_type, scope_class_id, scope_section_id, scope_student_ids, sibling_group_id, valid_from, valid_to) FROM stdin;
\.


--
-- Data for Name: fee_invoice_items; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fee_invoice_items (id, invoice_id, category_id, amount, discount_amount, paid_amount, due_amount, status, created_at, updated_at) FROM stdin;
\.


--
-- Data for Name: fee_invoices; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fee_invoices (id, student_id, academic_year_id, month, amount, discount_amount, discount_reason, fine_amount, total, paid_amount, due_amount, status, due_date, created_at, updated_at, previous_due, version, is_advance_invoice, advance_source_payment_id, is_carry_forward, source_invoice_id) FROM stdin;
\.


--
-- Data for Name: fee_payments; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fee_payments (id, fee_transaction_id, student_id, amount, payment_method, receipt_no, note, payment_date, created_at, updated_at, discount_amount, fine_amount, is_advance, advance_month, paid_amount, allocations) FROM stdin;
\.


--
-- Data for Name: fee_structure_items; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fee_structure_items (id, fee_structure_id, category_id, amount, is_optional, created_at, frequency, name) FROM stdin;
\.


--
-- Data for Name: fee_structure_versions; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fee_structure_versions (id, structure_id, version, name, categories, description, created_by, created_at) FROM stdin;
\.


--
-- Data for Name: fee_structures; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fee_structures (id, name, academic_year_id, class_id, total_amount, description, version, is_active, created_at, updated_at) FROM stdin;
\.


--
-- Data for Name: fee_student_assignments; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fee_student_assignments (id, student_id, fee_structure_id, academic_year_id, assigned_date, effective_from, effective_to, is_active, notes, created_by, created_at, updated_at) FROM stdin;
\.


--
-- Data for Name: fee_transactions; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fee_transactions (id, student_id, category_id, amount, paid_amount, payment_date, payment_method, receipt_no, status, due_date, remarks, created_at, invoice_no, month, transaction_type, due_amount, discount, fine, discount_id, fine_rule_id, fee_structure_id, updated_at) FROM stdin;
\.


--
-- Data for Name: finance_heads; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.finance_heads (id, organization_id, name, type, description, created_at, code, is_active) FROM stdin;
\.


--
-- Data for Name: finance_transactions; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.finance_transactions (id, organization_id, type, head_id, amount, date, description, payment_mode, reference, created_at, source_type, source_id, account_id, reference_id, updated_at, is_transfer) FROM stdin;
\.


--
-- Data for Name: financial_accounts; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.financial_accounts (id, account_name, account_number, type, bank_name, branch_name, current_balance, is_active, created_at, account_type, account_id, updated_at, account_category, is_balance_sheet) FROM stdin;
\.


--
-- Data for Name: financial_years; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.financial_years (id, year_name, start_date, end_date, is_closed, closed_at, created_at) FROM stdin;
ed61eb74-dd8c-4138-9a52-98ddad3f9610	2026	2026-01-01	2026-12-31	f	\N	2026-10-21 18:36:46.911448+00
9bccc058-7bd5-4d16-ba07-d90d1e96fea3	2027	2027-01-01	2027-12-31	f	\N	2026-10-21 18:36:46.911448+00
\.


--
-- Data for Name: fine_rules; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fine_rules (id, name, days_delay, fine_type, fine_value, max_fine, is_active, created_at) FROM stdin;
\.


--
-- Data for Name: gallery_images; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.gallery_images (id, image_url, caption, alt_text, display_order, is_active, created_at) FROM stdin;
\.


--
-- Data for Name: grading_rules; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.grading_rules (id, academic_year_id, grade_name, min_mark, max_mark, grade_point, remarks, is_default, is_active, created_at) FROM stdin;
\.


--
-- Data for Name: grading_system; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.grading_system (id, grade_name, min_mark, max_mark, grade_point, remarks, is_active, created_at, updated_at) FROM stdin;
\.


--
-- Data for Name: income_heads; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.income_heads (id, organization_id, name, type, description, created_at, code, is_active) FROM stdin;
\.


--
-- Data for Name: inventory_categories; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.inventory_categories (id, name, description, created_at, item_type, is_active) FROM stdin;
\.


--
-- Data for Name: inventory_issuance_items; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.inventory_issuance_items (id, issuance_id, item_id, quantity, created_at) FROM stdin;
\.


--
-- Data for Name: inventory_issuances; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.inventory_issuances (id, issue_no, issued_to_staff_id, issued_date, purpose, status, created_at, issuance_no, item_id, item_type, issued_to_type, issued_to_id, issued_to_name, quantity, unit, issuance_date) FROM stdin;
\.


--
-- Data for Name: inventory_items; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.inventory_items (id, item_code, name, category_id, item_type, unit, purchase_price, selling_price, current_stock, reorder_level, location_rack, created_at, is_active) FROM stdin;
\.


--
-- Data for Name: inventory_purchase_items; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.inventory_purchase_items (id, purchase_id, item_id, quantity, unit_price, total_price, created_at, purchase_price) FROM stdin;
\.


--
-- Data for Name: inventory_purchases; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.inventory_purchases (id, purchase_no, supplier_id, purchase_date, total_amount, paid_amount, due_amount, voucher_id, created_by, created_at, status, narration) FROM stdin;
\.


--
-- Data for Name: inventory_sale_items; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.inventory_sale_items (id, sale_id, item_id, quantity, unit_price, total_price, created_at) FROM stdin;
\.


--
-- Data for Name: inventory_sales; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.inventory_sales (id, invoice_no, student_id, sale_date, subtotal, discount, net_amount, paid_amount, due_amount, voucher_id, created_at, sale_no, status, narration) FROM stdin;
\.


--
-- Data for Name: inventory_stock_movements; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.inventory_stock_movements (id, item_id, academic_year_id, movement_type, quantity, unit_cost, reference_type, reference_id, movement_date, notes, created_at, created_by) FROM stdin;
\.


--
-- Data for Name: inventory_suppliers; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.inventory_suppliers (id, company_name, contact_person, phone, email, address, current_due, created_at, status) FROM stdin;
\.


--
-- Data for Name: inventory_transactions; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.inventory_transactions (id, product_id, type, quantity, price, date, remarks, created_at) FROM stdin;
\.


--
-- Data for Name: journal_entries; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.journal_entries (id, voucher_id, account_id, debit, credit, description, created_at) FROM stdin;
\.


--
-- Data for Name: landing_committee; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.landing_committee (id, name, role, phone, photo_url, display_order, is_active, created_at) FROM stdin;
9a347a89-ed4e-41f0-89af-d20927bbb52f	মোঃ তাজুল ইসলাম, বিবিএস	পরিচালক	01777584352	https://ouyekvjgtxmxhxpzdasn.supabase.co/storage/v1/object/public/landing-assets/committee/1792788931602-0rd642.jpg	1	t	2026-10-19 18:18:18.188553+00
e6c06928-9dad-4ce7-a35c-f90a6363e447	মোসাঃ সুমি আক্তার, BSS	সদস্য সচিব ও প্রধান শিক্ষক	০১৯২৩২৫৩৪৫৪	https://ouyekvjgtxmxhxpzdasn.supabase.co/storage/v1/object/public/landing-assets/committee/1792437608105-6dar34.jpg	3	t	2026-10-19 18:18:18.188553+00
dc604801-9787-40d7-bfb2-21f495486e21	মোঃ তাজুল ইসলাম, বিবিএস	পরিচালক	০০০০০০০০০০০০	https://ouyekvjgtxmxhxpzdasn.supabase.co/storage/v1/object/public/landing-assets/committee/1797604976753-r2gdgk.png	3	t	2026-12-18 14:43:05.288538+00
386eae6e-7cf2-4756-93ac-da9386d0a322	সুমি আক্তার	সদস্য	০০০০০০০০০০০০	https://ouyekvjgtxmxhxpzdasn.supabase.co/storage/v1/object/public/landing-assets/committee/1797605029859-shdtdb.jpg	4	t	2026-12-18 14:43:55.633738+00
\.


--
-- Data for Name: landing_settings; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.landing_settings (id, hero_image_url, hero_caption, hero_badge_text, tagline, director_name, director_title, director_quote, director_photo_url, head_teacher_name, head_teacher_title, head_teacher_quote, head_teacher_photo_url, goals, targets, meta_title, meta_description, meta_keywords, favicon_url, footer_text, google_map_embed_url, facebook_url, youtube_url, created_at, updated_at, medium_title, medium_subtitle, medium_quote, hero_image_url_1, hero_image_url_2, hero_image_url_3, hero_image_url_4) FROM stdin;
1	https://ouyekvjgtxmxhxpzdasn.supabase.co/storage/v1/object/public/landing-assets/hero/1792399723045-zde7lh.jpg	শাপলা কিন্ডারগার্টেন এন্ড প্রি-ক্যাডেট	\N	(প্লে-গ্রুপ থেকে পঞ্চম শ্রেণি পর্যন্ত)	মোঃ তাজুল ইসলাম, BBS	প্রতিষ্ঠাতা ও পরিচালক	“শিক্ষার আলো ছড়িয়ে একটি জ্ঞানভিত্তিক, মানবিক, নৈতিক ও সমৃদ্ধ জাতি গঠনে আমার অঙ্গীকার অব্যাহত থাকবে। আমি বিশ্বাস করি, প্রতিটি শিশুর মধ্যেই রয়েছে অসীম সম্ভাবনা। সঠিক শিক্ষা, সুন্দর পরিবেশ, যথাযথ পরিচর্যা ও অনুপ্রেরণার মাধ্যমে সেই সম্ভাবনাকে বিকশিত করা সম্ভব।\n\nএকটি আদর্শ শিক্ষা প্রতিষ্ঠান গড়ে তোলা কোনো একক ব্যক্তির পক্ষে সম্ভব নয়; বরং শিক্ষক, অভিভাবক, শিক্ষার্থী ও প্রতিষ্ঠানের পরিচালনা পর্ষদের সম্মিলিত প্রচেষ্টা, আন্তরিকতা ও দায়িত্বশীল অংশগ্রহণই পারে একটি প্রতিষ্ঠানের শিক্ষার গুণগত মান নিশ্চিত করতে।\n\nআমার লক্ষ্য শুধু শিক্ষার্থীদের ভালো ফলাফল অর্জনে সহায়তা করা নয়; বরং তাদের জ্ঞান, মেধা, মনন, সৃজনশীলতা, নৈতিকতা, দেশপ্রেম ও মানবিক মূল্যবোধে সমৃদ্ধ করে ভবিষ্যতের যোগ্য নাগরিক হিসেবে গড়ে তোলা।\n\nআমি এমন একটি শিক্ষাবান্ধব পরিবেশ প্রতিষ্ঠায় প্রতিশ্রুতিবদ্ধ, যেখানে প্রতিটি শিশু সমান সুযোগ, যত্ন, ভালোবাসা ও মর্যাদা নিয়ে বেড়ে উঠবে এবং নিজের স্বপ্ন বাস্তবায়নের আত্মবিশ্বাস অর্জন করবে।\n\nআমাদের সম্মিলিত প্রচেষ্টায় আজকের শিশুরাই আগামী দিনের আলোকিত মানুষ, দক্ষ নেতৃত্ব ও সমৃদ্ধ বাংলাদেশের নির্মাতা হয়ে উঠুক—এটাই আমার প্রত্যাশা।”	https://ouyekvjgtxmxhxpzdasn.supabase.co/storage/v1/object/public/landing-assets/leadership/1792788625511-fd9lsr.jpg	মোসাঃ সুমি আক্তার	প্রধান শিক্ষক ও সদস্য সচিব	“শিক্ষা শুধু পাঠ্যবইয়ের জ্ঞান অর্জনের মধ্যে সীমাবদ্ধ নয়; বরং শিক্ষার্থীর মেধা, মনন, নৈতিকতা, সৃজনশীলতা ও মানবিক গুণাবলির বিকাশের মাধ্যমে তাকে একজন আদর্শ মানুষ হিসেবে গড়ে তোলাই প্রকৃত শিক্ষার উদ্দেশ্য।\n\nআমাদের প্রধান লক্ষ্য হলো প্রতিটি শিক্ষার্থীর জন্য গুণগত মানসম্পন্ন, আনন্দময়, আধুনিক ও শিক্ষার্থীবান্ধব শিক্ষা নিশ্চিত করা। আমরা শিক্ষার্থীদের এমনভাবে গড়ে তুলতে চাই, যেন তারা আত্মবিশ্বাস, যুক্তিবোধ, সৃজনশীলতা ও প্রযুক্তিগত দক্ষতা অর্জনের মাধ্যমে পরিবর্তনশীল বিশ্ব ও ভবিষ্যতের বৈশ্বিক চ্যালেঞ্জ মোকাবিলায় সক্ষম হয়ে ওঠে।\n\nআমি বিশ্বাস করি, একজন শিক্ষকের দায়িত্ব শুধু পাঠদান করা নয়; বরং প্রতিটি শিক্ষার্থীর সুপ্ত প্রতিভা আবিষ্কার, তার সম্ভাবনার বিকাশ এবং নৈতিক ও মানবিক মূল্যবোধ গঠনে আন্তরিকভাবে পাশে থাকা।\n\nশিক্ষক, অভিভাবক ও প্রতিষ্ঠানের সম্মিলিত সহযোগিতা, শৃঙ্খলা, আন্তরিকতা ও দায়িত্বশীলতার মাধ্যমে আমরা একটি সুন্দর, নিরাপদ ও মানসম্মত শিক্ষার পরিবেশ গড়ে তুলতে প্রতিশ্রুতিবদ্ধ।\n\nআমাদের প্রত্যাশা, প্রতিটি শিক্ষার্থী জ্ঞান, দক্ষতা, সততা, দেশপ্রেম ও মানবিকতায় সমৃদ্ধ হয়ে পরিবার, সমাজ ও দেশের কল্যাণে গুরুত্বপূর্ণ অবদান রাখবে।”	https://ouyekvjgtxmxhxpzdasn.supabase.co/storage/v1/object/public/landing-assets/leadership/1792399865318-1y9337.jpg	["জাতীয় শিক্ষানীতির আলোকে শিশুর শারীরিক, মানসিক, সামাজিক, নৈতিক, মানবিক ও সাংস্কৃতিক বিকাশ সাধন করা। দেশপ্রেম, মুক্তিযুদ্ধের চেতনা, অসাম্প্রদায়িকতা, বিজ্ঞানমনস্কতা ও সৃজনশীলতায় উদ্বুদ্ধ করে আদর্শ নাগরিক হিসেবে গড়ে তোলা।", "প্রতিটি শিশুর মেধা, মনন ও সুপ্ত প্রতিভা বিকাশে আনন্দময়, নিরাপদ, বৈষম্যহীন ও শিশুবান্ধব পরিবেশ নিশ্চিত করা। মুখস্থনির্ভরতার পরিবর্তে মুক্তচিন্তা, অনুসন্ধিৎসা, বাস্তবজ্ঞান ও জীবনদক্ষতা অর্জনে উৎসাহিত করা।"]	["গুণগত ও জীবনমুখী শিক্ষা: জাতীয় শিক্ষাক্রম অনুসরণ করে বিজ্ঞানভিত্তিক, আধুনিক ও মানসম্মত শিক্ষা প্রদান করা। শিক্ষার্থীদের জ্ঞান, দক্ষতা ও মূল্যবোধের বিকাশ ঘটানো।", "নৈতিক ও দেশপ্রেমিক নাগরিক গঠন: মুক্তিযুদ্ধের চেতনা, দেশপ্রেম, জাতীয় ইতিহাস ও সংস্কৃতিতে উদ্বুদ্ধ করা। সততা, শৃঙ্খলা, মানবিকতা ও সামাজিক দায়িত্ববোধসম্পন্ন নাগরিক তৈরি করা।", "আনন্দময় ও শিশুকেন্দ্রিক শিক্ষা: ছবি, রং, মডেল, ছড়া, গল্প, গান ও খেলাধুলার মাধ্যমে আনন্দময় প্রাক-প্রাথমিক শিক্ষা নিশ্চিত করা। শিশুদের কৌতূহল, কল্পনাশক্তি ও সৃজনশীলতা বিকশিত করা।", "বিজ্ঞানমনস্ক ও প্রযুক্তিনির্ভর শিক্ষা: বিজ্ঞান, গণিত ও তথ্যপ্রযুক্তির প্রয়োগে আধুনিক শিক্ষা নিশ্চিত করা। যুক্তিবোধ, মুক্তচিন্তা, সমস্যা সমাধান ও উদ্ভাবনী দক্ষতা বৃদ্ধি করা।", "সমতাভিত্তিক আদর্শ শিক্ষা প্রতিষ্ঠান: সকল শিশুর সমান শিক্ষার সুযোগ, মর্যাদা ও নিরাপত্তা নিশ্চিত করা। দক্ষ শিক্ষক ও উন্নত শিক্ষাব্যবস্থার মাধ্যমে একটি আদর্শ মডেল শিক্ষা প্রতিষ্ঠান গড়ে তোলা।"]	Shapla Kindergarten & Pre-cadet 	Play-group to class Five	Shapla Kindergarten & Pre-cadet	https://ouyekvjgtxmxhxpzdasn.supabase.co/storage/v1/object/public/landing-assets/favicon/1797576737160-n5pff4.jpg	All rights reserved.	\N	\N	\N	2026-10-19 06:55:18.347878+00	2026-12-19 07:49:33.972128+00	বাংলা ও ইংরেজি	(প্রাথমিক মাধ্যম)	মাতৃভাষার ভিত্তিতে ইংরেজিতে দক্ষতা, এটাই আমাদের লক্ষ্য।	https://ouyekvjgtxmxhxpzdasn.supabase.co/storage/v1/object/public/landing-assets/hero/1792399723045-zde7lh.jpg	https://ouyekvjgtxmxhxpzdasn.supabase.co/storage/v1/object/public/landing-assets/hero/1797608516577-fsmuie.jpg	https://ouyekvjgtxmxhxpzdasn.supabase.co/storage/v1/object/public/landing-assets/hero/1797608472437-bjsjuh.jpg	https://ouyekvjgtxmxhxpzdasn.supabase.co/storage/v1/object/public/landing-assets/hero/1797608544280-emdd34.jpg
\.


--
-- Data for Name: leave_balances; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.leave_balances (id, staff_id, category_name, total_days, used_days, remaining_days, created_at, updated_at) FROM stdin;
\.


--
-- Data for Name: leave_categories; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.leave_categories (id, name, days_per_year, created_at) FROM stdin;
\.


--
-- Data for Name: leaves; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.leaves (id, staff_id, type, start_date, end_date, reason, status, approved_by, approved_at, created_at, user_type, student_id, updated_at) FROM stdin;
\.


--
-- Data for Name: migration_log; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.migration_log (id, migration_name, executed_at, status, details) FROM stdin;
\.


--
-- Data for Name: notices; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.notices (id, title, content, type, pinned, created_at) FROM stdin;
\.


--
-- Data for Name: notification_history; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.notification_history (id, student_id, guardian_name, channel, message, status, created_at) FROM stdin;
\.


--
-- Data for Name: notification_settings; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.notification_settings (id, enable_sms, enable_email, payment_notification, advance_notification, increment_notification, promotion_notification, sms_api_key, sms_sender_id, email_host, email_port, email_user, email_pass, created_at, updated_at) FROM stdin;
\.


--
-- Data for Name: notifications; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.notifications (id, organization_id, type, title, message, recipient_type, recipient_id, sent_at, is_read, created_at, status, channel) FROM stdin;
\.


--
-- Data for Name: organizations; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.organizations (id, name, address, phone, email, logo_url, created_at, updated_at) FROM stdin;
\.


--
-- Data for Name: payment_allocations; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.payment_allocations (id, payment_id, category_id, amount, month, allocation_type, created_at) FROM stdin;
\.


--
-- Data for Name: payment_refunds; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.payment_refunds (id, payment_id, invoice_id, refund_amount, refund_date, reason, status, approved_by, approved_at, processed_at, created_at) FROM stdin;
\.


--
-- Data for Name: pending_admissions; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.pending_admissions (id, reference_no, name, name_bn, father_name, mother_name, dob, gender, blood_group, particular_disease, birth_cert_no, class_id, section_id, academic_year_id, village, post_office, police_station, district, permanent_village, permanent_post_office, permanent_police_station, permanent_district, contact, fathers_contact, mothers_contact, email, whatsapp, photo_url, status, rejection_reason, source, applied_at, reviewed_by, reviewed_at, approved_student_id, created_at, updated_at, father_name_bn, mother_name_bn, father_nid_no, mother_nid_no) FROM stdin;
bc9197ec-deb0-44d0-9520-ec7653862f19	ADM-261222-3740	MST.TASNUBA AKTER	মোসাম্মৎ তাসনুবা আক্তার	MD.ABU TAHER	MST.KHADIJA AKTER	2020-12-01	female	B+	না	0	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	df0d6715-a9cf-402f-976d-267bb2d280e1	কুটুমপুর	সাহারপাড়	চান্দিনা	কুমিল্লা	কুটুমপুর	সাহারপার	ঐ	ঐ	01824144719	01824144719	0182414410	adritajahanjui234@gmail.com	01824144719	\N	approved	\N	public_form	2026-12-22 05:58:02.363+00	f77e6498-c942-49d8-8c7c-2ec4125529b7	2026-12-22 10:01:11.505+00	\N	2026-12-22 05:58:02.92672+00	2026-12-23 08:33:41.000383+00	মোঃ আবু তাহের	মোসাম্মৎ ; খাদিজা  আক্তার	0	0
b8e3f982-0a8d-461e-af3d-e2d2d80859e4	ADM-261222-8667	ABDULLAH AL EYAF	আব্দুল্লাহ আল-ইয়াফ	EMRAN	HABIBA AKTER	2021-03-04	male	O+	না	0	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	df0d6715-a9cf-402f-976d-267bb2d280e1	নাওতলা	মাধাইয়া	চান্দিনা	কুমিল্লা	ঐ	ঐ	ঐ	ঐ	01824674031	01824674031	01824674031	adritajahanjui139@gmail.com	01824674031	\N	approved	\N	public_form	2026-12-22 07:04:18.665+00	f77e6498-c942-49d8-8c7c-2ec4125529b7	2026-12-22 09:58:06.953+00	\N	2026-12-22 07:04:19.165731+00	2026-12-23 08:33:41.000383+00	ইমরান	হাবিব আক্তার	0	0
ffa171db-0cf6-4de2-9ca9-35da033bfbee	ADM-261222-8657	ABDULLAH  ANSARI	আব্দুল্লাহ আনসারী	KAMRUL	NIPA AKTER	2021-05-08	male	O+	না	0	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	df0d6715-a9cf-402f-976d-267bb2d280e1	কাজিয়াতল	কাজিয়াতল	মুরাদনগর	কুমিল্লা	ঐ	ঐ	ঐ	ঐ	01723133718	01823133410	01823133410	adritajahanjui135@gmail.com	01823133410	\N	approved	\N	public_form	2026-12-22 06:07:26.831+00	f77e6498-c942-49d8-8c7c-2ec4125529b7	2026-12-22 09:59:08.853+00	\N	2026-12-22 06:07:27.076112+00	2026-12-23 08:33:41.000383+00	কামরুল	নিপা আক্তার	0	0
a36abfe8-4f01-48e0-b038-e6526dd629b6	ADM-261222-6428	MD.TAMIM ISLAM	মোঃ তামিন  ইসলাম	ROBI ULLAH	TANIYA AKTER	2017-12-06	male	O+	না	0	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	a04f562a-ecc0-4e2a-b748-1cd6ca40ca2a	df0d6715-a9cf-402f-976d-267bb2d280e1	নাওতলা	মাধাইয়া	চান্দিনা	কুমিল্লা	ঐ	ঐ	ঐ	ঐ	01627143518	01672143518	01672143518	adritajahanj2345@gmail.com	01672143518	\N	approved	\N	public_form	2026-12-22 07:21:45.085+00	f77e6498-c942-49d8-8c7c-2ec4125529b7	2026-12-22 09:57:41.821+00	\N	2026-12-22 07:21:45.226948+00	2026-12-23 08:33:41.000383+00	রবি উল্লাহ	তানিয়া আক্তার	0	0
9fdf9a02-3c0b-40cc-adf7-04414a055aad	ADM-261222-2537	SOYAIBA ISLAM	সোয়াইবা ফাতেমা	NOBI ALOM	NURAIN	2020-04-03	female	A+	না	0	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	df0d6715-a9cf-402f-976d-267bb2d280e1	নাওতলা	মাধাইয়া	চান্দিনা	কুমিল্লা	ঐ	ঐ	ঐ	ঐ	01824144177	01824144717	01824144717	adritajahanjui138@gmail.com	01824144717	\N	approved	\N	public_form	2026-12-22 07:14:29.522+00	f77e6498-c942-49d8-8c7c-2ec4125529b7	2026-12-22 09:57:59.525+00	\N	2026-12-22 07:14:30.040847+00	2026-12-23 08:33:41.000383+00	নবী আলম	নূরাইন	0	0
6f26348a-19a3-4027-9da7-209cabc85e72	ADM-261222-7237	MD. ABU SAYED	মোঃ আবু সাঈদ	MD. HOSEN	MOUSHOMI AKTER	2019-11-08	male	B+	না	0	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	df0d6715-a9cf-402f-976d-267bb2d280e1	নাওতলা	মাধাইয়া	চান্দিনা	কুমিল্লা	\N	\N	\N	\N	01974991161	01974991161	01974991161	adritajahanjui125@gmail.com	01974991161	\N	approved	\N	public_form	2026-12-22 06:56:44.815+00	f77e6498-c942-49d8-8c7c-2ec4125529b7	2026-12-22 09:58:19.13+00	\N	2026-12-22 06:56:45.346841+00	2026-12-23 08:33:41.000383+00	মোহাম্মদ হোসেন	মৌসুমী আক্তার	0	0
47ff5f6d-3317-465d-a7e7-3f9628a55faf	ADM-261222-4998	MD.RAFI	মোঃ রাফি	SAGOR	MST.KOHINOR AKTER	2020-11-03	male	\N	না	0	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	df0d6715-a9cf-402f-976d-267bb2d280e1	মাধাইয়া	মাধাইয়া	চান্দিনা	কুমিল্লা	ঐ	ঐ	ঐ	ঐ	01349710225	01349710225	01349710225	adritajahanjui135@gmail.com	01349710225	\N	approved	\N	public_form	2026-12-22 06:45:06.673+00	f77e6498-c942-49d8-8c7c-2ec4125529b7	2026-12-22 09:58:28.822+00	\N	2026-12-22 06:45:07.206974+00	2026-12-23 08:33:41.000383+00	সাগর	মোসা ;কোহিনুর আক্তার	0	0
7c207036-8a11-416f-b533-3c4183d28060	ADM-261222-8644	FATEMA TUJ JUHRA	ফাতেমা তুজ জোহরা	SHRIFUL ISLAM	MSR.LOVNA	2021-02-05	female	A+	না	0	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	df0d6715-a9cf-402f-976d-267bb2d280e1	নাওতলা	মাধাইয়া	চান্দিনা	কুমিল্লা	ঐ	ঐ	ঐ	ঐ	01401676101	0140167101	0140167101	adritajahanjui135@gmail.com	0140167101	\N	approved	\N	public_form	2026-12-22 06:27:58.448+00	f77e6498-c942-49d8-8c7c-2ec4125529b7	2026-12-22 09:58:48.256+00	\N	2026-12-22 06:27:58.989327+00	2026-12-23 08:33:41.000383+00	শরিফুল ইসলাম	মোসাi: লোবনা	0	0
0ba497b5-4ca4-4349-ab47-e3830d9122f0	ADM-261222-5983	MORIUM ISLAM	মরিয়ম ইসলাম	ROBI ULLAH	TANIYA AKTER	2020-02-02	female	B+	না	0	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	df0d6715-a9cf-402f-976d-267bb2d280e1	নাওতলা	মাধাইয়া	চান্দিনা	কুমিল্লা	ঐ	ঐ	ঐ	ঐ	01627143518	01627143518	01627143518	adritajahanjui1200@gmail.com	01627143518	\N	approved	\N	public_form	2026-12-22 07:37:49.782+00	f77e6498-c942-49d8-8c7c-2ec4125529b7	2026-12-22 09:57:31.449+00	\N	2026-12-22 07:37:50.294596+00	2026-12-23 08:33:41.000383+00	রবি উল্লাহ	তানিয়া আক্তার	0	0
37473bf7-8fb2-4df1-bf2b-a177c96dc1ed	ADM-261222-4171	JANNATUL MIM	জান্নাতুল মিম	MAOLA MIYA	NORONNAHER	2021-12-03	female	A+	না	0	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	df0d6715-a9cf-402f-976d-267bb2d280e1	সাবের পুকুর পাড়	রাধানগর	চান্দিনা	কুমিল্লা	ঐ	ঐ	ঐ	ঐ	01891545126	01891545126	01891545126	adritajahanjui100@gmail.com	01891545126	\N	approved	\N	public_form	2026-12-22 06:15:58.129+00	f77e6498-c942-49d8-8c7c-2ec4125529b7	2026-12-22 09:58:58.08+00	\N	2026-12-22 06:15:58.651759+00	2026-12-23 08:33:41.000383+00	মাওলা মিয়া	নুরুন্নাহার	0	0
\.


--
-- Data for Name: pending_auth_creation; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.pending_auth_creation (id, entity_type, entity_id, email, full_name, role, status, attempts, last_error, created_at, processed_at) FROM stdin;
beca1c94-aba5-46e2-95a0-0d7bdf701fcd	student	4050942a-e4e6-4e93-95ba-cc8be624830d	adritajahanjui1200@gmail.com	MORIUM ISLAM	student	pending	0	\N	2026-12-22 09:57:31.180404+00	\N
e178d96b-0724-478c-b612-b2b8cba7ea3f	student	c016a9d1-3e79-4dbd-b242-1b24733a01e7	adritajahanj2345@gmail.com	MD.TAMIM ISLAM	student	pending	0	\N	2026-12-22 09:57:41.689996+00	\N
0aed05f6-6d33-4bb6-aa1c-3c3aaa297057	student	e2d9a396-58dc-4802-a8e2-be8e16d2b4e9	adritajahanjui138@gmail.com	SOYAIBA ISLAM	student	pending	0	\N	2026-12-22 09:57:59.392053+00	\N
a3c5735f-8e30-426e-b353-5f409c969c5a	student	dac81784-e516-42aa-bf4a-b6b65b60877b	adritajahanjui139@gmail.com	ABDULLAH AL EYAF	student	pending	0	\N	2026-12-22 09:58:06.749943+00	\N
8f41bacf-5dcf-4411-bf04-8512a2a4d410	student	45851b1e-8974-48ab-92ea-ec18ceab0694	adritajahanjui125@gmail.com	MD. ABU SAYED	student	pending	0	\N	2026-12-22 09:58:18.88765+00	\N
0dd47040-fa24-45c0-a5f2-0fc65302150b	student	61a60821-e13c-44a5-9bb4-0233f6850209	adritajahanjui135@gmail.com	MD.RAFI	student	pending	0	\N	2026-12-22 09:58:28.695833+00	\N
9f452f99-ada4-4225-9fee-6b967191e5f2	student	86fa6d27-6cf3-4f5c-b4b1-7978002a14d0	adritajahanjui135@gmail.com	FATEMA TUJ JUHRA	student	pending	0	\N	2026-12-22 09:58:48.115056+00	\N
823377f1-2863-41e5-ae5a-e8556e8a70fa	student	bd5822c6-bfed-47c6-a92d-195006087b46	adritajahanjui100@gmail.com	JANNATUL MIM	student	pending	0	\N	2026-12-22 09:58:57.949158+00	\N
b8d63457-f854-453f-99bb-5176f7c234d3	student	c8374621-e6e0-456a-9818-c6917155ff23	adritajahanjui135@gmail.com	ABDULLAH  ANSARI	student	pending	0	\N	2026-12-22 09:59:08.678567+00	\N
95ec7810-cb64-40a5-8425-5c71f59a5be9	student	96866b81-d8cb-4ca5-a5ca-e9b710847061	adritajahanjui234@gmail.com	MST.TASNUBA AKTER	student	pending	0	\N	2026-12-22 10:01:11.326127+00	\N
294a6c61-c985-4256-aa06-0ab3caa6e49b	student	089c0485-8147-4a3c-abb4-725a1edad045	2027-n-006@kindererp.local	Test Prefix Student	student	pending	0	\N	2026-12-22 18:04:46.816815+00	\N
461f226f-3633-404b-80bc-a73068750d27	student	09268833-d2f5-4c8f-8ace-6ea00ee1a30e	halima@gmail.com	Mosa. Halima Tuj	student	pending	0	\N	2026-12-22 18:07:08.108594+00	\N
4ab5acc3-8b52-4cb5-ae47-6e1832a0ce84	student	d603cb9a-105a-47a9-96a1-df98f30338a7	abida@gmail.com	Abida Islam	student	pending	0	\N	2026-12-22 18:07:08.108594+00	\N
953bc672-d304-4440-90e3-a53119cf0e8b	student	46b772b8-587f-4631-864e-f19790e31fe9	abu2@gmail.com	Abu Bakar Siddique	student	pending	0	\N	2026-12-22 18:07:08.108594+00	\N
f0536145-4023-41c5-8880-050baf065f40	student	90ad1078-bf3c-4ee1-8cb9-99e3e74f11cf	maisha@gmail.com	Maisha Nur	student	pending	0	\N	2026-12-22 18:07:08.108594+00	\N
c737b2f6-7760-4d64-a41d-19b022b6c5ba	student	3d04f89c-ec8b-47fe-939d-f621636267dc	ayman@gmail.com	Ayman Labib	student	pending	0	\N	2026-12-22 18:07:08.108594+00	\N
5851adce-5987-4e2e-912e-bc1bd47cacd9	student	cb6cebe8-247d-4ddf-988c-d0be140cbf29	abdullah3@gmail.com	Abdullah Al Naim	student	pending	0	\N	2026-12-22 18:07:08.108594+00	\N
a3de4f46-bd9c-4dd8-b57c-d6354adacd72	student	786d82e0-0124-45a4-9738-1a12958d9e8c	oyon@gmail.com	Oyon Roy	student	pending	0	\N	2026-12-22 18:07:08.108594+00	\N
27a3cfc4-beae-4716-9e02-2f49d1df18a4	student	3d9156ff-20eb-435c-929a-63d1b807d1e1	adiyat@gmail.com	Adiyat Hossain	student	pending	0	\N	2026-12-22 18:07:08.108594+00	\N
69c6306e-b65a-4dde-bb49-7e17f8c761f7	student	da198a78-1b99-4f2d-8dfc-18eaa129efb2	maisha2@gmail.com	Maisha Akter	student	pending	0	\N	2026-12-22 18:07:08.108594+00	\N
62d2384c-034c-4da1-8417-406fd127e955	student	cd1eb3e6-43aa-4b00-af45-f64d4a9166e6	jui@gmail.com	Jui Roy	student	pending	0	\N	2026-12-22 18:07:08.108594+00	\N
fdd817d7-dd62-401c-9452-7ab0fc36a093	student	c804eb29-68d6-4e15-a56f-ca30695a115f	samiya@gmail.com	Samiya Jahan	student	pending	0	\N	2026-12-22 18:07:08.108594+00	\N
cbc64ed3-30b0-4d07-924d-a34dcba7703e	student	c24acbcb-ba52-44c9-b624-a5ea0027cacf	abdullah4@gmail.com	Abdullah Ahad	student	pending	0	\N	2026-12-22 18:07:08.108594+00	\N
1a8cf310-bc89-4e01-a8f7-7fac92eaf0b7	student	80bb0cff-346f-48c4-b73d-e823b2e90794	amena@gmail.com	Mosa. Amena	student	pending	0	\N	2026-12-22 18:07:08.108594+00	\N
101ad415-4715-4195-acc6-fa0e6a831bcf	student	262364ba-07e1-4d8f-86ed-74dcf146b522	rakib@gmail.com	Rakib	student	pending	0	\N	2026-12-22 18:07:08.108594+00	\N
009d40ca-f8e8-477e-8e53-1399d6da928b	student	e3334500-adbd-4749-96cd-f36e91bb0d7c	tabassum2@gmail.com	Tabassum	student	pending	0	\N	2026-12-22 18:07:08.108594+00	\N
575b1123-e46d-4766-8ebf-722d8dbd5f41	student	91798d1d-963c-4e55-a41a-4fa9d00dcead	minhaj@gmail.com	Md. Minhaj	student	pending	0	\N	2026-12-22 18:07:08.108594+00	\N
80755bb8-6014-4a29-b0ef-c2083c977a93	student	c2c14bd2-6075-4d0e-bee4-bc296c107bda	samiya2@gmail.com	Samiya Islam	student	pending	0	\N	2026-12-22 18:07:08.108594+00	\N
867356dc-83e9-4d45-8b7d-572dd8e42fc0	student	650bf04c-4d1f-436f-a5f2-03d4a5532fc7	jahan@gmail.com	Jahan Mahmud Ahad	student	pending	0	\N	2026-12-22 18:07:08.108594+00	\N
28635089-bb3f-4893-8865-f9d26b1f4261	student	11db85ba-af1e-46e7-8f5f-a884c04cd913	snigdhajit@gmail.com	Snigdhajit Roy Surja	student	pending	0	\N	2026-12-22 18:07:08.108594+00	\N
ceb262b9-ff13-4c8b-8d4b-97435f4c1854	student	0a13d0d4-4130-4676-b4b6-cdb41e621759	jahid@gmail.com	Jahid Hasan	student	pending	0	\N	2026-12-22 18:07:08.108594+00	\N
8342855b-fa64-41bc-9d93-25cdbeafaaf9	student	9afabee9-0488-4162-ad64-2235898cb4b0	jannat@gmail.com	Jannat Akter	student	pending	0	\N	2026-12-22 18:07:08.108594+00	\N
ff2b7d6b-19e7-418d-ba00-d7c0df79798c	student	12c03b99-8d96-46e2-a56b-ad13252e4d00	rahul@gmail.com	Rahul Islam	student	pending	0	\N	2026-12-22 18:09:50.648911+00	\N
ff4a8600-6d56-486c-922f-64e4934d121a	student	016b67a7-e288-4f9d-a85e-95650dc55f12	jobayer@gmail.com	Jobayer Ahmed	student	pending	0	\N	2026-12-22 18:09:50.648911+00	\N
a254e586-3f96-47a7-972d-6fc2b10b8f6a	student	1b959517-bf70-4c67-9186-4bfee53d1e11	abdullah.skg@gmail.com	Abdullah Al Sami	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
26462e71-edf8-4548-8857-53134c7b565f	student	6215f5a2-8b9f-4dde-94f7-937e571cecb4	tabassum.skg@gmail.com	Mosa. Tabassum Akter	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
9bde82a5-9813-447d-a8ca-c2d9f8a765ac	student	f0c0453a-aee1-483f-a663-00fda0301778	jannatul.skg@gmail.com	Jannatul Mim	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
e8f549b7-f2a3-40c3-b837-c9581abef69e	student	526da4dc-016f-4e50-ae71-cb3badef036c	fatema.skg@gmail.com	Fatema Tuj Johra	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
5f22af33-3ea0-476f-8e51-06de6c024093	student	25d05494-479a-4b6d-a3e5-9611ca16801c	rafi.skg@gmail.com	Md. Rafi	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
75bbe78b-784a-490e-ba7a-64ab34630e12	student	27373886-f494-4476-a2cb-5e82e7845993	abu.skg@gmail.com	Md. Abu Said	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
98be2b0c-644b-48af-820f-2623efbe2115	student	fa7a06d0-1314-4619-baa6-152be48e115a	halima.skg@gmail.com	Mosa. Halima Tuj	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
3746be16-df8c-4576-8b44-de78738bb796	student	ca5d794a-5ef2-49f1-abda-665beed75f05	soyaira.skg@gmail.com	Soyaira Fatema	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
a6a0dd2b-c1b3-45d2-ad40-c8ed0ca41950	student	535e4088-ce5c-40ae-92bc-edb6fd0860ba	abdullah2.skg@gmail.com	Abdullah Al Iyas	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
2a988e9a-cd10-4e3a-b18c-9d69a977aed2	student	46370f6e-6e22-4dd7-b5e3-96b7bc8aea56	tamim.skg@gmail.com	Md. Tamim Is.	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
c9994152-e310-448a-8969-c4780836bf68	student	d74b7858-e0de-4adf-beba-bbf752c2f998	mariyam.skg@gmail.com	Mariyam Islam	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
1bb9f74f-aba7-4238-bd3b-908fa94c6584	student	301f56d6-32ee-430e-a65d-2028bd9784ac	abida.skg@gmail.com	Abida Islam	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
5585de9d-2837-4f34-9425-e46a8024e3bc	student	d995cc1f-2472-45d7-b53b-4ae9ae36b92c	abu2.skg@gmail.com	Abu Bakar Siddique	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
f112d002-34ab-4e23-8929-3845c86a19c9	student	7b20b294-4416-4e10-b544-f11ee9f9f69f	maisha.skg@gmail.com	Maisha Nur	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
b90ef2fb-20fc-46ac-891f-2c971e9ad343	student	ac135157-6a70-401f-9644-055f8cac62ab	ayman.skg@gmail.com	Ayman Labib	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
ca4b3e9d-eecf-4adf-8fda-3fad8a44fe4b	student	eb41c6a4-33f4-48cc-9b4d-e94bb8f2430c	abdullah3.skg@gmail.com	Abdullah Al Naim	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
f715c200-b476-433b-80f5-8a8346231203	student	c762ec73-6a93-4b5b-8c8b-6882e11f40a2	ayon.skg@gmail.com	Ayon Roy	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
7ed609f9-7302-481a-bb6a-a45a3f67c4db	student	78edf60e-8177-46db-934b-1284f7549286	adiyat.skg@gmail.com	Adiyat Hossain	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
369358ae-bd80-4640-80a1-bea7867c449c	student	9292ca02-70a7-46f0-a751-818a9ec11401	maisha2.skg@gmail.com	Maisha Akter	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
d9d8fbe0-809d-43df-a6a6-491b0fcd7d5a	student	e22032be-1d27-41e9-868b-118ac131b46b	rahma.skg@gmail.com	Rahma Islam	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
aaf8b270-7255-45d8-8dee-7b03cfc743da	student	fdd5750c-bffa-45b9-98b0-e2edb64b66a5	jui.skg@gmail.com	Jui Roy	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
146d995d-d0df-4a84-b2d8-ceaae2f83a58	student	cc4fc833-e107-4971-87eb-8ff871c104ab	samiya.skg@gmail.com	Samiya Jahan	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
d2691034-82a4-4af8-9af3-ff155772b101	student	a868e400-ee69-454f-8811-7b255c346cb3	abdullah4.skg@gmail.com	Abdullah Al Mamun	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
658f45b5-a395-4a36-9b4f-b37c6e750f84	student	03f3d4ea-e629-4500-86d5-d1005a03781d	taslima.skg@gmail.com	Mosa. Taslima	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
2aa2f10f-2c88-4ad0-9ddc-e0ded2ed5375	student	1576d6bb-abc6-49b9-9738-e6a95be9a6ac	rakib.skg@gmail.com	Rakib	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
95b90f90-f3a9-4689-8a07-c44ff0b481be	student	340eb530-ab04-4c95-94bb-2d1394b8579a	tabassum2.skg@gmail.com	Tabassum	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
da2c0913-2b0d-4851-ab63-283640d8eb88	student	170633f5-4f94-49f3-b8f5-61c89474cdd3	minhaj.skg@gmail.com	Md. Minhaj	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
23c00232-7034-4b9e-a628-3ef716984de9	student	e62e7dad-96ed-4459-aa3b-0e79434aa05f	samiya2.skg@gmail.com	Samiya Islam	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
7b92afb5-a8ad-4cd4-8dae-d81b94f32e5a	student	c543ddd3-667d-4fa4-930c-4abdba13f653	jahan.skg@gmail.com	Jahan Mahmud Ayan	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
2d990d65-4343-4a16-b9b5-519f51e50b61	student	325b5799-f6d4-4624-a18f-824a9fbdfd91	mipping.skg@gmail.com	Mipping Roy Surjo	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
08c1dc58-4ffa-427b-b550-82b7ade9d5b5	student	9f6ee9c5-4ea0-4de8-a4f3-e7550525a069	jahid.skg@gmail.com	Jahid Hasan	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
57465a06-dd1e-46ac-ad28-033c06d57fb3	student	8a76d3bb-0305-4df6-abab-d8370166cff3	jannat.skg@gmail.com	Jannat Akter	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
c2c14ef1-0744-450e-8876-eb44d72d1819	student	2b8f71b3-5ffa-4665-bb67-e48ec1bac564	jobayer.skg@gmail.com	Jobayer Ahmed	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
b3233af8-e7bd-44f3-93b9-90048350409a	student	069dc63a-e2e2-46d9-8af2-517a2175a25f	irfan.skg@gmail.com	Irfan Islam	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
c5c7dfc3-f874-4d29-9e19-ddcec785c9a5	student	fefc35e7-a983-4eb5-ad33-d46514ef7405	jihab.skg@gmail.com	Jihab Uddin	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
ade54ed8-ed08-4a95-9123-e8711bc8d6fd	student	ba7da57f-2dd2-401f-952f-62947bfa62bb	soikot.skg@gmail.com	Soikot	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
3e285693-6885-4483-9a69-f7b10abefb4d	student	fbdade8f-6cbe-4290-9e36-3d03c8169b99	abib.skg@gmail.com	Abib	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
7992d5db-11cf-4a6d-94af-97376fc3a942	student	88be06fc-940e-4265-b8d2-d98918890e75	tahfimul.skg@gmail.com	Tahfimul Is. Kaif	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
9f7cf40e-ec42-4e7a-a5de-8ede28e3ecd9	student	9f1f29d9-4de3-49ad-9c70-855579c0b1b6	atoa.skg@gmail.com	Atoa Islam	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
3695ca1c-3628-43e5-9c2e-a16a28be6ac0	student	63e49473-0a84-46e5-b049-f89b8c458e96	foysana.skg@gmail.com	Foysana Af. Kafin	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
3c4c91b0-ec67-41be-b7e0-82c857313406	student	1e921466-eefe-4859-94bc-977998ee6967	abiyan.skg@gmail.com	Abiyan Ah. Rafi	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
f8b64340-49cb-44a7-94b4-7e71bf3fdff5	student	1d788056-4926-4512-9c4c-ba54678968ff	miftahul.skg@gmail.com	Miftahul Jannat	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
4beace04-76ad-4804-838d-8cddc9529cbb	student	056f6cfe-ed16-48d7-8493-6e1c6fc83314	afiya.skg@gmail.com	Mosa. Afiya Akter	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
ccd42df7-d0c6-4bce-92af-cb4d9ef4d641	student	34879123-d77a-4e4a-97a7-a261abcd4297	saimul.skg@gmail.com	Saimul Is. Koayir	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
69b1145a-1f8f-47ea-be05-0baf32f2cb88	student	ca793605-dc79-4c91-afd8-bdb322629ebf	safwan.skg@gmail.com	Safwan Riyaj	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
175cdb6a-c885-4ee0-911f-7f3e20731fb7	student	f0974bc9-6dfa-4dd6-b026-5383ac51d692	abdul.skg@gmail.com	Abdul Al Rayan	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
57ae432f-2e6a-4b06-85f6-9997010d8611	student	d807d59b-24da-4ca8-8866-c20df30afd34	takiya.skg@gmail.com	Takiya Sultana Jobi	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
38edb4ca-de9c-4211-aaef-a19ac33a92ca	student	c25462fa-aa82-4183-bcd4-f3d485ea6105	syed.skg@gmail.com	Syed Nohor Azad	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
5d89ed50-6d0e-47ea-8f09-292b917a1777	student	8a4ef170-3ca6-410e-bbab-6c9eb4110fc1	jannatul2.skg@gmail.com	Jannatul Mawa	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
b210f9f0-bfdc-4a40-8f40-c69ff4fb41b2	student	cf08c59c-bfd7-4196-a430-fd8ef6e9057e	abdullah5.skg@gmail.com	Abdullah Al Sami	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
dcb719fc-0dd9-4785-a6ee-eca01a0ca587	student	149572f0-a1be-47c1-9555-a58f2949f936	abdi.skg@gmail.com	Abdi Al Hasib	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
b9bd838f-220b-4c40-812a-a1529c5f737a	student	8a9d1313-12cc-4b29-8f00-49d6bae6eac9	imad.skg@gmail.com	Imad Hossain	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
7a7841ed-cb35-4441-a7c6-3185eb5fb242	student	aead128a-b88c-4221-b5f9-cfef47ba0119	aditya.skg@gmail.com	Aditya Debnath	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
b7381bbd-c800-4e0c-badc-7589b3a71628	student	f6947544-b2ca-47a0-9fae-5eb09ea3615f	abrar.skg@gmail.com	Abrar Tahsin	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
be439626-571f-418b-950d-6cb2d74010c4	student	061d9c77-32d9-44b3-bb90-af0781a1d59e	afnan.skg@gmail.com	Afnan Jahan Mishi	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
52d651e7-136e-48ed-9ae0-8af2bf76268f	student	1bf5b70c-73ba-42ea-829a-ab5e61dfdca7	khadija.skg@gmail.com	Khadija Islam Mortoza	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
18b86857-dd92-4d89-9dfa-e5eb288a7a1d	student	e01556ff-1d87-41bf-9f37-70ba1e52ce67	lamiya.skg@gmail.com	Lamiya Akter	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
58adb5dc-7c6d-4896-8774-009f9173ef13	student	662d62f6-d5d9-42f8-b5d9-c656cef4508a	ariyan.skg@gmail.com	Ariyan Kabir	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
19ae71a9-3459-4a23-bad7-dd0182b3c626	student	29e4d487-1276-419f-abf0-c138196a439d	abdullah6.skg@gmail.com	Abdullah Al Rafi	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
08b956a4-cef6-4afc-a78e-90b85b1d3586	student	79de39d7-4b3e-43d2-aadd-ac5a5dce948e	jobayer2.skg@gmail.com	Jobayer Ah. Araf	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
e17d8c44-7c31-4196-8409-cfc7e79de73a	student	12eddf63-6ade-42b4-bfd4-d29b9aaf3e17	jannat2.skg@gmail.com	Jannat Hossain	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
82b4b85d-343e-4b5b-be2f-b4f3d658b542	student	f72bf37f-3cfc-449c-91db-2ab80b7e7079	jannatul3.skg@gmail.com	Jannatul Is. Jamiya	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
b74f20a3-79d0-4f67-b467-bf8294e69f88	student	54cf7cd3-1b7a-4908-9ade-45bfd24a3c8d	abdur.skg@gmail.com	Abdur Rahman	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
99d77544-c25c-4514-8659-ffcf5b76640d	student	645c35c5-3549-418c-9c27-13a7e4b57567	sadjida.skg@gmail.com	Sadjida Akter	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
48965352-fd9c-43ce-a4c7-ccf966b96d72	student	8848c571-89a5-423e-9b9e-3c0bddd55fa7	fayjul.skg@gmail.com	Md. Fayjul Karim Sagor	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
fb6468b3-3eea-44aa-a225-32d57e88760b	student	dacc7fbc-65d4-4eb7-84b5-0a4dd6db4de0	saif.skg@gmail.com	Saif Islam	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
8c53d0d1-d498-40ce-99f4-d96e9b61846a	student	7d1a5107-5661-491b-9505-9847c25e2805	tripti.skg@gmail.com	Tripti Debnath	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
b444e5e9-6c5d-4413-8cb7-181179e6813e	student	5d0b7b7c-553e-4da6-88bc-9833ba2f43b5	naima.skg@gmail.com	Naima Isa Tohfa	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
88df25eb-052f-457b-b450-2865a568af39	student	63f01757-2093-4e89-8e09-eff522ac1d92	abdullah7.skg@gmail.com	Md. Abdullah	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
44791397-3744-4463-b475-9d8c4c2acb1c	student	06064d29-fb08-4f17-9c07-5408aaaabfdd	ayesha.skg@gmail.com	Ayesha Siddika	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
3e3c76e1-5459-4c58-879e-f9cb3e2fbf73	student	e8a4a84a-3016-4d1b-a0c2-190eeb958b95	raitul.skg@gmail.com	Raitul Is. Arif	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
ca74de52-348f-48e0-8010-9b402b5117aa	student	bca2b3aa-9d18-4c76-b047-2ce6feb7a160	israt.skg@gmail.com	Israt Jahan Fahima	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
5cf15642-d801-49b2-931a-52d76852ecd8	student	681d4256-73af-4c9a-a661-e5348180fb65	mariyam2.skg@gmail.com	Mariyam Akter	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
e7ecade4-4e6b-430f-8f7f-fd0fa20b7897	student	57e9a849-fc57-42b7-872d-942010fca04d	ingar.skg@gmail.com	Ingar A. Sayra	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
adfeb1ba-25b6-4324-98c2-5ac324f3dfb2	student	eb6a1fa3-bf2e-4e47-b626-9b3a89654d8b	a.skg@gmail.com	A. Rahman Al Mamun	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
5ec7cbd7-22ce-4a97-9319-1309fb4f2c88	student	001c5200-32fb-448c-a9f4-66b269f53856	tanha.skg@gmail.com	Tanha Akter Rafiya	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
b8fd106e-ab2b-477e-b63e-15d6fc0e9bf3	student	fbfd85d4-fcd9-41ac-aa6b-bf63459b915f	takiya2.skg@gmail.com	Takiya Sultana	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
aa22a59c-0ba1-405b-9439-daadb8b25f8a	student	6e359539-ec15-4dd2-8423-ddbf696dd13c	adiba.skg@gmail.com	Adiba Tasnim	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
8a3e052c-9a70-435a-85eb-fccb885243d3	student	601176f8-8406-4bda-aae2-6490fc166d25	samiya3.skg@gmail.com	Samiya Akter	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
c79fdcf3-c533-46d3-a4db-abbe5ea37bd0	student	1fd46a2b-cdb8-4091-b4a6-d8d2eea8af21	ahnaf.skg@gmail.com	Ahnaf Mahmud	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
562f3006-215b-41a8-a940-4332d963f1d9	student	e62bcfe1-02be-49ca-8302-df179fb2ad81	sabiha.skg@gmail.com	Sabiha Is. Laya	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
8bf7bc7c-e243-4ff7-b644-76b9fb895ec8	student	aec61267-d327-4d29-86b4-be50287c375a	maisha3.skg@gmail.com	Maisha Akter	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
b12fcade-69be-4a00-9281-7d7b7806ba93	student	1e69b285-ddf7-4d63-99f9-1b243e664649	taba.skg@gmail.com	Taba Islam Jeri	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
8e1d3b98-ad28-4105-a1f6-0d3e3a6b4758	student	7519cb38-4f52-49e2-9918-55ad1c97517a	mushihaz.skg@gmail.com	Mushihaz	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
e518c5cd-0b80-4e63-a2c8-7eae7eec58e0	student	f747db3f-e2e7-4f2e-b439-6639e875d87b	umme.skg@gmail.com	Umme Habiba	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
05281aa5-4a06-4dd2-a883-ec5b45db15a4	student	0b52a49b-e1c0-4c85-a38e-69235e583855	adiba2.skg@gmail.com	Adiba	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
9850e24c-8cb0-45b3-8300-ec20647e3b7d	student	a2b79ca1-8ea8-4b8f-972f-95077345895e	yusuf.skg@gmail.com	Md. Yusuf Ahmed	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
848d0de7-01ee-4d3b-961b-e4ae1095a22b	student	9d648d7a-6ed4-4655-8d5e-21bd29c8f82b	nihan.skg@gmail.com	Md. Nihan	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
7d998152-0add-4b4a-9491-ec8185121cd9	student	59548241-17a9-4437-8cd7-030924477009	mahisha.skg@gmail.com	Mahisha Akter	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
668b1807-ce43-487e-9c84-151b4a7a0f8b	student	39630ea5-5f6b-4dc3-859e-ab169fcad850	hussain.skg@gmail.com	Hussain Hossain	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
ef205159-c47f-482d-a7c9-9412d3e1834e	student	b3f96438-cd3f-4849-9976-84a0ac0ab8fe	adnar.skg@gmail.com	Adnar Mahmud	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
7c905580-fb6e-4b38-aa19-3c3c59622692	student	47f33301-f1c7-4b75-891d-3f8c696b1cbf	rahad.skg@gmail.com	Rahad Kazi Nur	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
909ea599-8a8e-4ae3-9b44-c52ac3f6cc8d	student	ca8e163c-7966-42e4-b27b-735213d98b6d	arafat.skg@gmail.com	Arafat	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
e43a5f2b-032f-4466-ba99-b213ee95bf2b	student	84dfec39-8e48-4eda-b19b-626cccf31cd3	fateha.skg@gmail.com	Fateha Is. Fiha	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
75b175ce-e1a5-4666-ac98-517fbfb7e36a	student	75310822-632a-4de2-954b-d60a959ff2da	afra.skg@gmail.com	Afra Ibnat Farin	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
0df35da6-6c08-4c9c-b371-b89eac71cfee	student	9c365732-3fbc-4159-9918-a4ee1e205c82	samiya4.skg@gmail.com	Samiya Akter	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
b3eee2c8-72f6-403a-a4d3-e8e3bd84c932	student	5c209bee-005b-4b8c-9ba1-e6d8d6d18f5e	abdullah8.skg@gmail.com	Abdullah Abrar Ya	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
0a5023a5-26d3-4004-be4d-dea2a62f5717	student	d94d254d-6982-4725-8683-f497113c483b	sahitya.skg@gmail.com	Sahitya Biswas	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
a2b8250f-4404-40a0-8137-bdc2a915e5e8	student	cb54ca1b-4342-4105-a646-cb9129df7024	farhan.skg@gmail.com	Farhan Sawdagar	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
be9c1c29-279f-4af9-8c07-05fc18d05109	student	4c894a90-d57b-4264-b1c1-d90ff826b476	arafat2.skg@gmail.com	Arafat Hossain	student	pending	0	\N	2026-12-23 09:12:22.652719+00	\N
ed64d5f8-5c10-4d37-b7cb-a23360ba9433	student	65c40e52-d6c7-4f2a-b7c3-e39bafe0aa9c	amir.skg@gmail.com	Amir Hamza	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
d117b486-ba9f-46cb-832f-664df941173c	student	77051509-8361-42d8-bdb0-20b4dbdf5055	abu3.skg@gmail.com	Abu Bakar	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
9b54abe5-c8c3-4c78-b176-98c51d84e897	student	99e799b4-15d7-4aa9-b63a-093e373f0770	abdullah9.skg@gmail.com	Abdullah Hossain	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
24c94e53-d622-45b4-866b-88f37867a5eb	student	8a336579-22a3-40d7-9296-64c49537e92d	nabila.skg@gmail.com	Nabila Sultana Sabiya	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
d2bb4928-981d-4494-b2d2-990fc7c71a7e	student	e82e9d86-a0e0-4810-a04d-04fad2acab0b	sayma.skg@gmail.com	Sayma Akter	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
f8734079-1e77-4fc6-bfce-7ceb4933bd54	student	afa747f9-292b-4856-80c0-38d3df300c57	tohfa.skg@gmail.com	Tohfa Is. Afra	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
c69a8496-8ceb-4b13-a869-433c989ce158	student	68be05b0-26b9-413d-9e2d-4b28f9845980	afnan2.skg@gmail.com	Afnan Jahan Mariyam	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
938f1cb3-b215-450a-a7fd-3eb2a3e94ec6	student	d2ae4bfb-511e-4bd9-8234-47c1e8a152ba	hazrat.skg@gmail.com	Hazrat Ali	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
3a1a429a-0188-4a8f-a74b-1cdef3983198	student	6c7f35df-eba6-4419-822b-2a78b97e6288	nafisa.skg@gmail.com	Nafisa Akter	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
14751261-2279-45be-a460-5e2f7669a88d	student	93997053-d0b6-4aa9-9ff1-64d681780264	mushfika.skg@gmail.com	Mushfika Alam Mim	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
3e98e615-b34c-452f-ada1-4cc68906e132	student	b18823c7-ec63-471d-86b8-ab9ca64e7907	abdul2.skg@gmail.com	Abdul Kader	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
eee0d549-6b7a-42d1-9763-dc24154d5c7e	student	975212a7-c07f-4293-a8af-31f77833b9d4	muntahin.skg@gmail.com	Muntahin Raiyan	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
c61a3fe4-d19a-43f4-b3d5-5cee0c6f1641	student	9e0853e6-2500-46aa-8759-9a39f35c3ffe	toya.skg@gmail.com	Mosa. Toya	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
8f087ee8-2223-47c9-a49d-af7cdc1c3fc1	student	4a63366d-2286-4487-a248-5fa928be2081	abir.skg@gmail.com	Abir Islam	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
14cda72d-a44c-4b16-9c08-f6995cd246dd	student	a64aaccd-7562-43e4-9764-90b5520e41d2	arisha.skg@gmail.com	Arisha Afrin Toya	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
6678fa50-d6bc-4685-9b51-c8c24a14d832	student	fc28ef3f-72b4-421a-b611-e801970c4bcf	alifa.skg@gmail.com	Alifa Is. Bushra	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
e22f3fc6-972e-4b13-97c6-9afb7feeddec	student	ca489b61-c18d-4425-a781-0e17d5067c4c	arjuda.skg@gmail.com	Arjuda Sultana Jeli	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
6462d27d-8bee-4d7e-9bd3-839497a7bf56	student	3c3fd423-2556-47a6-b41c-ba8056efee78	ifran.skg@gmail.com	Md. Ifran	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
358ff3a9-b911-40ec-8da3-eee0c1fe1112	student	1ae4b06a-f01d-447e-8519-d9aa056a81b2	salman.skg@gmail.com	Salman Sarkar	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
d20a9b32-1a64-4c72-ba36-f420bb488395	student	9d988e3c-a236-403f-9e87-3fb348eb218a	afif.skg@gmail.com	Md. Afif Hossain	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
28846864-b9c4-4843-8313-07830f4be7e8	student	cd886d2d-87ec-4bc1-b37b-dd84fc0ff7d2	nurunahar.skg@gmail.com	Nurunahar	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
4be3cbe3-ef7c-4931-96b7-5e3636bcb101	student	d9b13052-e733-4194-b2a1-10b2751cd786	ibrahim.skg@gmail.com	Ibrahim	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
0620ba58-4235-4874-bb44-7f95ecac8d64	student	6cb14122-449d-47f1-a2d2-42b6be8201e0	mariyam3.skg@gmail.com	Mariyam	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
62d7b35e-4b4a-470e-a49c-d23c25e5dfb3	student	beacfa15-b397-4ab9-bdf3-f2d50cf75ee9	adiba3.skg@gmail.com	Adiba Islam	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
41f4a5ac-8f71-4a19-a36d-75aded6545c4	student	57ad56ad-daa7-4dc4-b54e-f991b264b1a0	meher.skg@gmail.com	Meher Abrin	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
7a4b54d8-c1b0-4c7b-a8f3-5118d8b5b4ce	student	de07f71e-e278-4aed-91b9-ecc41e6ab5e5	mohana.skg@gmail.com	Mohana Sarkar	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
dc51c187-3039-4ea9-8507-1127669c5a51	student	018ced94-d65f-4e13-8c79-fbbf1d3e8fb7	osman.skg@gmail.com	Md. Osman Goni	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
86025033-0696-4c97-aa8f-68188e1a18f8	student	dfcb3a22-6eca-457e-92b2-458410a44230	nafisa2.skg@gmail.com	Nafisa Jahan	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
e05cca4f-5ae4-4d80-bdc4-231ab6f9b12e	student	6bc4f59f-4229-40d3-ab70-38eb6bca2c66	ahad.skg@gmail.com	Md. Ahad	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
1b9da25e-2e3a-4227-baa2-aa8a2717e83f	student	b4d9ae71-bc06-4266-9ab0-bb65a1726828	jobayer3.skg@gmail.com	Jobayer Abdullah	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
4036d4ea-f4e5-41fd-b5ca-af07dab24135	student	a4cb6341-f13a-41be-9967-f459f7e2512b	saifa.skg@gmail.com	Saifa Is. Binte Adam	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
1e6bac52-4f3d-401c-a12e-89c2ca956db1	student	f5a4a8e3-4ed2-462a-aee2-5e54daaa7d2b	ayman2.skg@gmail.com	Ayman	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
bd50355e-7615-496b-9e21-c92aed4f799d	student	c8a7cf3a-e29e-4afc-b2d0-ecd450f86724	rahma2.skg@gmail.com	Rahma Akter	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
4c8d3b29-d9d2-466c-905f-d54f46383a78	student	d20729b8-00b2-4aa6-ab7b-5dbba8fa1904	fahad.skg@gmail.com	Fahad Hossain	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
5306c95c-962b-42b5-81f0-c1549fd35aa9	student	58d03702-a31f-4b42-a4e1-96a84f3afd52	tahmid.skg@gmail.com	Tahmid Ah. Omar	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
c1275235-8af1-4917-b99f-4cd8face0112	student	b5a60d18-304a-41f4-88f8-67327e58cdaa	meher2.skg@gmail.com	Meher Is. Nata	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
94f08fc6-acea-49ce-a87d-13225039d410	student	d013fc7f-46ac-4eb2-8666-6b96865212e9	fahim.skg@gmail.com	Md. Fahim	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
c44e082a-7b80-4010-9d3b-a07b33fbf6dc	student	3461d082-0549-44d5-887e-13815c54993c	puja.skg@gmail.com	Puja Rani	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
14c9c9f6-20c3-46e2-91d9-5cc942cefe33	student	4d7c6fc6-41d4-4b6e-ba1c-9303d1bdcb4f	rafsan.skg@gmail.com	Rafsan	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
795a8007-0be2-48b8-809e-56af1135f566	student	3c97ffe8-823e-4cc5-ad71-e978bbb4b2ac	tamanna.skg@gmail.com	Tamanna	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
9673ae62-3fb2-4d33-bf7c-052107b802c8	student	02b32135-b085-4b05-a133-3838caf59341	nusrat.skg@gmail.com	Nusrat Jahan	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
979a1709-db27-4b08-ae7f-1202d35d665c	student	4128b790-cb11-439d-ab3d-a36f19df24ff	umme2.skg@gmail.com	Umme Amara	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
4a80e66e-95e5-4e62-ac1e-8bfe21c2b10d	student	d9147b91-2469-4730-9a32-c57fdd39bbe3	tanvir.skg@gmail.com	Tanvir	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
6bd95036-0261-4308-b0cc-c656029e2243	student	c712de77-41c9-4ab5-8da9-d351cc501366	abriya.skg@gmail.com	Abriya	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
b8edb636-52c8-4c45-8915-66fbc821285c	student	40c601d8-4221-43d3-a680-03c0160d28fa	ayman3.skg@gmail.com	Ayman	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
33e01f72-3b78-421d-a918-1845a6aa4b2d	student	acb95e80-e253-427e-9e26-58b697524d7c	afi.skg@gmail.com	Afi	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
afcd98db-921d-4495-9414-f4fb3d3efd21	student	c4b367f7-e15b-4e2f-9a25-764e30e4629f	aniya.skg@gmail.com	Aniya	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
49c39c43-8d10-47b6-a8ee-c82a894e4f6f	student	0c4f1a74-821f-4962-9083-dff68a7537d5	humaira.skg@gmail.com	Humaira	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
36695bd2-7b97-4d8b-9cce-5d8dec34247b	student	f6081819-febb-46e8-9e35-b206bc8c2093	junaid.skg@gmail.com	Junaid Ah. Habib	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
8a1d69cc-434b-434a-903e-d0489d8b0d96	student	bc87deac-b5db-4919-a6f0-3d49f68272e9	bayjid.skg@gmail.com	Bayjid Bostami	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
6795db1a-be0e-4950-a4b4-46971bbb9b06	student	d4de635b-d89c-4efb-b512-8707ced9d936	maisha4.skg@gmail.com	Maisha Ibne Taba	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
cc932fe7-a854-4f62-b674-adec554ead8e	student	bf519090-1f0e-4b27-ae04-3a00821a88c3	joydeb.skg@gmail.com	Joydeb Chandra Sarkar	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
aeb913e5-a567-44bf-8a0a-d6f926032441	student	76125a98-97ac-4ac4-837c-c20415027f5e	radhika.skg@gmail.com	Radhika Rani Sarkar	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
c6af0bbc-23ce-4a01-84c2-9ddc6d9878df	student	57440c61-eacc-41d6-91a4-62f14cbd3b94	jannatul4.skg@gmail.com	Jannatul Nur Nafija	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
0b3744ba-1c84-42f6-8bf5-3159656c372e	student	d97d162b-e52a-4dbb-93c2-7967f0c1322b	tasin.skg@gmail.com	Tasin Ahmed	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
720ebbb2-af90-49bb-a649-3c40c128e875	student	5a552db5-df63-4106-901c-f8ef54402cd6	anika.skg@gmail.com	Anika Airin	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
2326fd07-0479-449f-8a2f-2adc4de52216	student	e5054758-af9b-4f6a-9229-26e41a937e39	jihad.skg@gmail.com	Jihad Sarkar	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
105d35b8-23ec-4d01-be72-401ca929556c	student	d604792d-8adc-41ca-851c-8a31a7086317	tasfiya.skg@gmail.com	Tasfiya Akter Eva	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
183d4765-5684-4bcc-9172-7baa49da40dc	student	46ea2a6e-cd8d-4eec-a4c7-0700dbee601a	fariya.skg@gmail.com	Fariya Akter	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
45230892-499d-4e7e-8355-31302afa5607	student	32915e06-d85c-4b44-8859-10ab0fdd3be5	jihad2.skg@gmail.com	Jihad Chowdhury	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
69b82cca-f782-4f7d-b35e-759e24b0aebb	student	81bec67e-ea74-4b18-9bac-4e4828de97c5	forhad.skg@gmail.com	Forhad Reza	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
70b354f9-0bb7-4bce-a2e1-757eed6c6b19	student	21fb4720-7355-46db-a554-23a42aa2e815	sumaiya.skg@gmail.com	Sumaiya Akter	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
16977800-636f-4626-8600-c1359e3cf0f6	student	a34b5178-9f4b-4dba-a4c5-9071b7311ee6	mushfika2.skg@gmail.com	Mushfika A. Taspiya	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
6741094f-d2ce-47f6-97f5-a4bed97afbcf	student	f7320f3a-7423-4881-8fa6-d0e4fbe16a51	ayesha2.skg@gmail.com	Ayesha Siddika	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
2b2b908d-8277-4c0f-879a-ec226913485e	student	088def49-0b29-4cb5-b5aa-481645ea9814	ahsan.skg@gmail.com	Ahsan Habib	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
9936e7fe-86e8-491b-899b-11ef57383130	student	22d1ccd6-526a-421d-888e-064f26dc5034	farhan2.skg@gmail.com	Farhan Uddin	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
162c27aa-e21b-4865-8053-48fa6c56f870	student	fb23ce50-37e7-469e-82b2-f29187effccb	hujaifa.skg@gmail.com	Hujaifa	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
cd85df9e-a919-46f9-9d14-7cb566e4c478	student	5b53415b-e1e3-4e50-ac1d-1c1f265ce763	abdur2.skg@gmail.com	Abdur Rahman	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
7fffbbd6-4e0b-4de9-983e-be85b23bb1db	student	7891b79a-a80d-4d49-828d-b9c4e4f1e423	ikra.skg@gmail.com	Ikra Akter	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
3de7c957-5fc5-43f3-b79a-4514617e3213	student	4420f43f-a9a6-42dc-8cb3-4ff9a20c5b29	arhi.skg@gmail.com	Arhi Is. Numaira	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
22a64884-59d0-4c05-aa2f-504d9807e538	student	982a088e-e8a0-442c-a19a-099c03e80edf	umme3.skg@gmail.com	Umme Umaira Jahan	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
0403a787-20cf-40ad-ac3c-704be06fee6e	student	9481c967-2da1-4ed3-995c-139b2d063a46	abdur3.skg@gmail.com	Abdur Rahman	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
04f01a7c-a6ed-45c9-8517-894d07fced94	student	68fa3936-c8ae-4c41-ac9b-981fdf5cd72c	murtahin.skg@gmail.com	Murtahin Ah.	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
807be25c-2a96-41ef-97f5-f07168b7d8f8	student	79d76ae9-b669-4ff8-98b4-eef6ba423aa1	hafsa.skg@gmail.com	Hafsa Ahmed	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
e202c107-41a2-45f6-9fb7-f072e1abec5e	student	0b7195df-bf32-480d-9a37-167d9e2575ca	mursalin.skg@gmail.com	Mursalin Ah. Rafsan	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
7ddb5fbc-f9d3-4345-8298-b6cebb80693a	student	732e66b5-7964-445a-9ca6-c8a368ac8691	arifa.skg@gmail.com	Arifa	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
c918cccf-1b4e-47be-b484-5d4cd44ccd65	student	3f7361d5-8311-457d-b0bd-63357274640d	arafat3.skg@gmail.com	Arafat	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
4136cf3e-e9b4-497e-aabb-cd714baa0c48	student	ffd579f4-049e-474f-acf3-4ecfd8ef0d09	mariyam4.skg@gmail.com	Mariyam Sultana	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
1e983389-0aec-4b7b-91cf-9bddc71d48e3	student	b0478449-1efb-4c62-9050-0d9e2838f3fc	yunus.skg@gmail.com	Yunus	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
47a6f11d-6709-4c2f-a4ce-1b813e1dc0c7	student	9cffcc9a-b6ed-4b0c-abbf-aef4020da5fd	tahmid2.skg@gmail.com	Tahmid Ismail	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
bea8a949-a759-4225-b7df-535e03935ea2	student	0676042b-7744-454b-a398-e1bd3e490ca2	yasin.skg@gmail.com	Yasin Arafat	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
f8a2305f-a273-4476-9362-5f0129cddb7f	student	21982cf7-1c7a-496e-86a6-ca05f7d79806	alif.skg@gmail.com	Alif Hossain	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
6baa1f5d-1a08-48f8-a8e9-24bc658a7231	student	4760ae0a-3671-4367-97d7-c16557b0b5eb	safayetur.skg@gmail.com	Safayetur Rah.	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
f66c4bfd-3d68-44a3-9ce1-00a8d8988a08	student	d20efc43-376e-43c3-954e-f1780c14764d	tamim2.skg@gmail.com	Tamim Ahmed	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
d546275a-7a55-412d-8828-8c4fde89aae7	student	500e5178-fa99-4396-84e0-d23aabf1ff1d	hujaifa2.skg@gmail.com	Hujaifa Jahan	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
228177d7-2a43-4b2d-923d-8259bfa420d3	student	05ef2f50-5983-49aa-80b0-41d9076e7deb	najifa.skg@gmail.com	Najifa Akter	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
9e2f5e62-7cc1-47c7-974e-2980aaa73c49	student	2be21839-4288-46e4-8059-6f73ccc3e005	ashraful.skg@gmail.com	Ashraful Ah.	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
c72d1500-c41e-412c-ba08-08f8dae81e6f	student	4d2d3dfb-988e-4f64-a61e-1ec8aea8dc3f	nusrat2.skg@gmail.com	Nusrat Fariha	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
550fdcf4-3844-40e0-933a-fa8b9ef2ea14	student	0aad4672-a820-48e2-a652-863592a3a648	tawhid.skg@gmail.com	Tawhid Islam	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
caddd4e8-a94f-43ac-a4ea-7aa6c4ba88bf	student	2d4aee31-eeb1-4a81-924d-9dc2c8a013a3	umme4.skg@gmail.com	Umme Hafsa	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
981512b4-3eab-451e-bcb8-f54a3f7a3f63	student	5d25a2e4-f749-4ba4-8d8b-e1a5bb7d294f	adiba4.skg@gmail.com	Adiba Sultana	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
b3514cc9-9f20-43d8-8c05-692ca7149d59	student	60da2f4d-ad48-45bb-9e5e-20f20306a494	ayesha3.skg@gmail.com	Ayesha Siddika	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
6bdbc366-d513-4548-9529-5fd1f1924546	student	e502f600-2cd8-4abe-a5ab-de06c47a506d	shifa.skg@gmail.com	Shifa Islam	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
4e84f155-dc69-4523-a05b-bfaa0c3ee4f6	student	1d1b302a-5059-4252-8b92-4c14674f99a4	tanjid.skg@gmail.com	Tanjid Is. Miraj	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
27584322-6838-4f90-9489-336af99b3ad6	student	7cfa1a8f-3ad0-4984-b6ab-e15779fafa91	s.skg@gmail.com	S. A. Farabi	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
7e5f06f5-1725-49d1-8ef1-81f01c672ef9	student	59ffd95f-7de2-458f-b260-792663381064	samiya5.skg@gmail.com	Samiya Sultana	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
fcf3248f-4f08-41fd-9816-afe4e7a551a5	student	10c7b459-f19c-46cd-9a1a-c38e93afa46e	sohana.skg@gmail.com	Sohana	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
f441a83d-8317-4246-8094-bc9de079bf72	student	80338c49-1f01-4476-9a63-24d50d689252	rayhan.skg@gmail.com	Rayhan Ahmed	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
a7f7a1ff-eadc-442d-83ad-b5f7c54deaa2	student	e5373676-d4cd-4c15-a38e-bcdeef693ae2	rafsan2.skg@gmail.com	Rafsan Ahmed	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
320a3cac-06ea-469b-a9c3-c5113e06e1dd	student	a120c8fb-4d64-48d4-8ff6-6179ba7ff29f	ikram.skg@gmail.com	Ikram	student	pending	0	\N	2026-12-23 09:12:23.661042+00	\N
41f0394a-5960-4c6f-b7af-ebf2e6cc41c3	student	d4d17d59-bffd-47f2-a025-6253242a3f2a	israt2.skg@gmail.com	Israt Jahan	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
59b2a01b-77b0-4fb4-af58-70806e3bbb04	student	0811dd56-f763-4cb2-b641-5bdb6cd494d8	nusrat3.skg@gmail.com	Nusrat Jahan	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
14565fb9-6100-4648-9917-4a1e2daf9d59	student	8bd011c1-e09f-4814-9abb-1285ab540342	humaira2.skg@gmail.com	Humaira Jahan	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
3d3e40bd-5c1d-4ac6-86f4-7a06562c2892	student	e7647964-fb74-4993-b30d-e78be4c5c49c	maymuna.skg@gmail.com	Maymuna Akter	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
e7928af9-cecb-40a6-adce-f73240a8aec5	student	73012f10-421d-4da3-9520-79dfabe241c9	abdul3.skg@gmail.com	Abdul Al Fahad	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
db875428-c79e-419c-8445-5be72cad3bb8	student	5cdd7810-8a92-4eba-9c5c-2aa5c6c5f0db	abdul4.skg@gmail.com	Abdul Ahad	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
3226e7db-9d18-4b9f-ba83-3fd61716cec4	student	58cab1c8-52f9-41f1-9367-bcaa502619d7	moshiur.skg@gmail.com	Moshiur Rahman	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
396326ab-ebee-4d54-bd51-2848291b1cdd	student	08ff35d6-440b-48d0-9f80-82d5fc0d401e	mithila.skg@gmail.com	Mithila A. Jannat	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
b08c31cf-7720-4381-8ba5-5881d25e72cb	student	4f7e060b-ab58-49c1-b05c-1fd509622965	naifa.skg@gmail.com	Naifa Islam	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
b3f02312-1ca5-49ac-ac7a-bb9bf3ebc143	student	ee7c56e5-3541-4909-8c1f-81ef70f608a0	aradhya.skg@gmail.com	Aradhya Rani Roy	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
0b4ebd9a-f518-44dd-9351-1c422f7e7798	student	ec795ee2-6d46-4f09-9d88-74bf8e121b11	nusrat4.skg@gmail.com	Nusrat Jahan	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
60ce5fed-f8c2-4f0b-b622-617eafceda3e	student	14414cf7-7aa9-426c-88ca-fe2bcd05a0ae	marjana.skg@gmail.com	Marjana Akter	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
f75de8f8-0088-417c-98bd-ab1b3444aa00	student	642cee6e-990a-4c17-99f9-193888292a76	nusrat5.skg@gmail.com	Nusrat Jahan	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
01d48bbd-44cc-45c7-9404-fdf5d5ee0742	student	59636a12-4105-46ac-818f-396b11e0992a	rabeya.skg@gmail.com	Rabeya	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
4a269ed6-44ce-44ad-ac31-0dec874a4479	student	fcd562fb-b910-4d3a-9f4d-9dc4a5682767	rayhan2.skg@gmail.com	Rayhan Jamil	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
02630ff7-5304-48d0-bef9-dcc6e7974852	student	89c94e27-713e-4c86-b70e-bdbbc6a3a087	abraham.skg@gmail.com	Abraham Ahmed	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
43cd0918-49eb-4847-a345-b1bd8f9eaa5f	student	fdbaa468-4a7b-4795-8fa2-9204a6a98cfd	abdur4.skg@gmail.com	Abdur Rahman	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
e78f3d01-c9ca-4f84-aea3-0a71b23c56b1	student	16a1fc09-b9dc-4b92-a07f-9cf2e47f9c7a	tahmida.skg@gmail.com	Tahmida Akter	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
c90b9711-a072-458e-a021-4f721a30b377	student	ccba53c7-086e-4279-978c-69f3f86de7cd	farhana.skg@gmail.com	Farhana Akter	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
0375e33f-665d-4716-ad09-fe6adaad4881	student	44fb9dda-7fee-4aa9-b2dd-db3af78e25c7	toyeba.skg@gmail.com	Toyeba Akter	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
e1ae787b-cee9-4508-96fa-2eee5c9b4a22	student	f5e53e54-f76d-47bd-907b-56971215c783	rafiqul.skg@gmail.com	Rafiqul Is.	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
d484e721-0903-4484-9151-538a62db266c	student	c161d428-2963-4481-8293-8e297cfe6471	abdullah10.skg@gmail.com	Md. Abdullah	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
1cd30ab9-d4a3-4bb1-b178-200092c5170c	student	a14156ae-1d07-496d-a326-fcfa6f3caf32	marjana2.skg@gmail.com	Marjana Is. Merin	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
1650a96f-7792-4315-ba0f-0bbd85f393d5	student	5d10201a-9a66-4c4c-abc1-7b1337b64d47	shahporan.skg@gmail.com	Shahporan	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
bc7927c4-eab3-44f6-b20b-c162bcac7b14	student	c57eb180-7b08-49a2-811e-18da6534251c	atoa2.skg@gmail.com	Atoa Goni	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
0d43f0e3-f193-4276-a3e7-75d172ecff3c	student	d737b4f9-fa7a-4d5a-98c2-aca7f4bec1bd	abdullah11.skg@gmail.com	Abdullah Al Amin	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
69df37de-b138-4bc7-8040-3a27e893c0c8	student	f83f5df1-9328-467c-82d1-d5fb7bba350c	labib.skg@gmail.com	Labib Mahmud Mafi	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
c71ab996-3f7e-4ef9-94c4-9a18c1f1a47a	student	4b053ee5-1c29-40e1-86b1-dfadf21196bc	sidratul.skg@gmail.com	Sidratul Muntaha	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
f09f74df-67ab-44c6-b475-b7d00b2e3f41	student	21e45d17-4b3a-4942-9a1b-175d7589bebd	toma.skg@gmail.com	Toma Rani Sarkar	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
6d518596-5117-4af9-abf5-6fb54ec6588b	student	d92179db-249d-47bd-91e1-bb10922d4765	noha.skg@gmail.com	Noha Akter	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
5fdf3851-8067-46f0-accc-088174a515c8	student	fe3ea042-f226-43dc-ac7b-a89fb4057443	bayjid2.skg@gmail.com	Bayjid Ahmed	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
0b945165-12f7-4cdf-8ae6-17cb19ba33e1	student	4d9f559d-674c-4e5f-a51c-21d5d0a48e58	ilma.skg@gmail.com	Ilma Akter	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
75e6177f-9a6e-423b-8393-cd90c78c5d9a	student	122fea12-9a95-40ff-9063-b85e4668fa49	mim.skg@gmail.com	Mim Akter	student	pending	0	\N	2026-12-23 09:12:24.443562+00	\N
\.


--
-- Data for Name: products; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.products (id, organization_id, name, sku, category, description, purchase_price, sale_price, quantity, min_quantity, unit, photo_url, created_at, updated_at) FROM stdin;
\.


--
-- Data for Name: profiles; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.profiles (id, email, full_name, phone, avatar_url, organization_id, role, created_at, updated_at, nid_no, blood_group, gender, dob, father_name, mother_name, address) FROM stdin;
f77e6498-c942-49d8-8c7c-2ec4125529b7	shapla.kindergarten@gmail.com	Supper Admin	01777584352	\N	\N	admin	2026-12-18 19:11:26.567178+00	2026-12-18 19:11:26.567178+00	\N	\N	\N	\N	\N	\N	\N
467fe82b-66d9-4d85-9fbf-fa0e06407f84	teacher@skg.com	Teacher	\N	\N	\N	teacher	2026-12-21 17:58:20.769508+00	2026-12-21 17:58:20.991+00	\N	\N	\N	\N	\N	\N	\N
\.


--
-- Data for Name: questions; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.questions (id, organization_id, subject_id, type, question, options, correct_answer, marks, difficulty, tags, created_at) FROM stdin;
\.


--
-- Data for Name: result_publish_log; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.result_publish_log (id, term_id, class_id, section_id, published_by, published_at, notification_sent, notes) FROM stdin;
\.


--
-- Data for Name: role_menu_permissions; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.role_menu_permissions (id, role, menu_key, can_view, can_manage, created_at, updated_at) FROM stdin;
69612a77-e3c9-4997-abe0-087afded4537	teacher	dashboard	t	t	2026-12-21 18:00:07.073706+00	2026-12-21 18:00:06.481+00
1e227510-8b00-4f6e-89c6-ee00e59319df	teacher	students	t	t	2026-12-21 18:00:07.073706+00	2026-12-21 18:00:06.481+00
47d89176-bdcb-4682-8086-dc989da87e5a	teacher	staff	t	t	2026-12-21 18:00:07.073706+00	2026-12-21 18:00:06.481+00
2881ca57-4981-421a-846f-8b192298c1a0	teacher	fees	f	f	2026-12-21 18:00:07.073706+00	2026-12-21 18:00:06.481+00
a51ea4ca-ac69-4fe8-affd-8fc09ec8bbf2	teacher	attendance	f	f	2026-12-21 18:00:07.073706+00	2026-12-21 18:00:06.481+00
740cead4-c9e0-4043-b635-90311aea1465	teacher	exams	f	f	2026-12-21 18:00:07.073706+00	2026-12-21 18:00:06.481+00
bea1406c-bed3-4fc4-8656-44c2cac16d76	teacher	inventory	f	f	2026-12-21 18:00:07.073706+00	2026-12-21 18:00:06.481+00
e035e93d-8fd6-44ac-9487-45a8be14d9b0	teacher	finance	f	f	2026-12-21 18:00:07.073706+00	2026-12-21 18:00:06.481+00
04a17b54-e6f4-4d47-8abc-93138e1a5ebc	teacher	notifications	f	f	2026-12-21 18:00:07.073706+00	2026-12-21 18:00:06.481+00
f83f202a-6a5b-4dc4-85f7-3e47a79a772f	teacher	reports	f	f	2026-12-21 18:00:07.073706+00	2026-12-21 18:00:06.481+00
c9c3ae52-ceee-4476-a71d-2f5dafb38de6	teacher	settings	f	f	2026-12-21 18:00:07.073706+00	2026-12-21 18:00:06.481+00
eb76fc56-51ac-45e8-bda1-490deb0d5b64	teacher	my-results	f	f	2026-12-21 18:00:07.073706+00	2026-12-21 18:00:06.481+00
256f837f-abd6-4963-aebb-f26bfd7ac1d4	teacher	my-attendance	t	t	2026-12-21 18:00:07.073706+00	2026-12-21 18:00:06.481+00
1b0f51df-b2d0-4462-9f4f-623d1f7dceac	teacher	my-fees	f	f	2026-12-21 18:00:07.073706+00	2026-12-21 18:00:06.481+00
\.


--
-- Data for Name: roles; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.roles (id, name, permissions, created_at, updated_at) FROM stdin;
\.


--
-- Data for Name: salary_advances; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.salary_advances (id, staff_id, amount, advance_date, reason, total_installments, paid_installments, installment_amount, status, created_at) FROM stdin;
\.


--
-- Data for Name: salary_balances; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.salary_balances (id, staff_id, month, year, expected_salary, paid_amount, balance, adjustment_from, status, created_at, updated_at, due_amount, due_date) FROM stdin;
\.


--
-- Data for Name: salary_categories; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.salary_categories (id, organization_id, name, basic, hra, da, allowances, deductions, created_at, is_active, due_day) FROM stdin;
\.


--
-- Data for Name: salary_increments; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.salary_increments (id, staff_id, old_salary, new_salary, increment_percentage, effective_from, reason, created_by, created_at) FROM stdin;
\.


--
-- Data for Name: salary_notifications; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.salary_notifications (id, staff_id, type, title, message, sent_via, sent_at, status, is_read, created_at) FROM stdin;
\.


--
-- Data for Name: salary_payments; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.salary_payments (id, staff_id, amount, month, year, payment_date, payment_method, status, created_at) FROM stdin;
\.


--
-- Data for Name: salary_promotions; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.salary_promotions (id, staff_id, old_designation, new_designation, old_salary_category_id, new_salary_category_id, effective_from, increment_amount, reason, created_at) FROM stdin;
\.


--
-- Data for Name: salary_version_history; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.salary_version_history (id, salary_id, staff_id, old_total, new_total, changed_by, change_reason, changed_at) FROM stdin;
\.


--
-- Data for Name: scholarship_applications; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.scholarship_applications (id, student_id, discount_id, academic_year_id, percentage, amount, reason, approved_by, approved_at, valid_from, valid_to, status, created_at, updated_at) FROM stdin;
\.


--
-- Data for Name: school_features; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.school_features (id, title, description, icon_name, color_class, display_order, is_active, created_at, updated_at) FROM stdin;
2097aeb9-5e73-430f-b61c-95c7b1c088f8	নিরাপদ ও নির্ভরযোগ্য	ডেটা সুরক্ষা ও নিয়মিত ব্যাকআপ।	Shield	bg-emerald-500	2	t	2026-10-19 06:55:18.347878+00	2026-10-19 06:55:18.347878+00
4b65d761-1317-4b09-b9af-2e5229d5e511	অভিজ্ঞ ও দক্ষ শিক্ষক	দক্ষ, অভিজ্ঞ ও স্নেহশীল শিক্ষক মণ্ডলী।	BookOpen	bg-amber-500	3	t	2026-10-19 06:55:18.347878+00	2026-10-19 06:55:18.347878+00
0f0e71a5-fb55-432e-a53a-2e394256ea4f	স্মার্ট ক্লাসরুম	আধুনিক প্রযুক্তি ও সৃজনশীল শিক্ষা।	Users	bg-purple-500	4	t	2026-10-19 06:55:18.347878+00	2026-10-19 06:55:18.347878+00
22f8e9d4-6ca5-4e75-af9a-3e09e0c7d885	শিশুর সার্বিক বিকাশ	শিক্ষা, নৈতিকতা, সংস্কৃতি ও মূল্যবোধের চর্চা।	Heart	bg-rose-500	5	t	2026-10-19 06:55:18.347878+00	2026-10-19 06:55:18.347878+00
f51edceb-dce1-4d2e-a8b9-d9d735b2fd9f	উজ্জ্বল ভবিষ্যৎ	ভবিষ্যৎ নেতৃত্বের জন্য সঠিক প্রস্তুতি।	Trophy	bg-teal-500	6	t	2026-10-19 06:55:18.347878+00	2026-10-19 06:55:18.347878+00
646cde89-8f48-4464-b8e1-1e35812242fc	ডিজিটাল স্কুল ম্যানেজমেন্ট	সব কাজ এখন অনলাইনে, সহজ ও দ্রুত।	Monitor	bg-[#0a4d8c]	1	t	2026-10-19 06:55:18.347878+00	2026-10-19 06:55:18.347878+00
\.


--
-- Data for Name: school_settings; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.school_settings (id, school_name, school_address, school_phone, school_email, school_logo, school_watermark, created_at, updated_at, half_day_after, is_friday_off, is_saturday_off, sms_notification_enabled, school_start_time, late_after, school_end_time) FROM stdin;
1	শাপলা কিন্ডারগার্টেন এন্ড প্রি-ক্যাডেট	নাওতলা, মাধাইয়া বাজার, চান্দিনা, কুমিল্লা।\nEMIS:4103061, https://shapla-kindergarten.vercel.app/	01923253454	shapla.kindergarten@gmail.com	https://ouyekvjgtxmxhxpzdasn.supabase.co/storage/v1/object/public/school-assets/logo-1797875802917.jpeg	\N	2026-06-19 06:26:18.944088	2026-12-21 17:56:46.922	00:00:00	t	t	t	09:00:00	09:05:00	14:15:00
\.


--
-- Data for Name: sections; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.sections (id, class_id, name, capacity, class_teacher_id, created_at, organization_id) FROM stdin;
baa38fc4-96dd-4346-a56a-2b5b5b79fab8	050ecbc4-9b09-4cec-a926-e405dd8cec42	B (Girl)	40	\N	2026-12-21 17:41:55.604965+00	\N
a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	0c7d468d-10ff-4e26-ad44-225455e18933	A (Boy)	40	\N	2026-12-21 17:42:36.901329+00	\N
fefc6396-ce7d-48f4-8ed2-e75130e503a5	0c7d468d-10ff-4e26-ad44-225455e18933	B (Girl)	40	\N	2026-12-21 17:42:48.655578+00	\N
3ee50c5e-4fc4-420c-8069-1da056fdea32	294102be-d5dd-430f-b4e5-8b38839f72f2	A (Boy)	40	\N	2026-12-21 17:43:33.450946+00	\N
03f89d59-e3e7-4c28-a59e-6a6817d1f0ff	294102be-d5dd-430f-b4e5-8b38839f72f2	B (Girl)	40	\N	2026-12-21 17:43:55.712549+00	\N
87afda95-faa4-4f78-8796-d7cc8d034878	294102be-d5dd-430f-b4e5-8b38839f72f2	Boy & Girl	40	\N	2026-12-21 17:44:15.506295+00	\N
78a874d5-5a6d-403c-87e3-d090aad6ac4c	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	A (Boy)	40	\N	2026-12-21 17:44:47.36203+00	\N
649ea269-6e4f-40f4-8506-8eccfc1073e6	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	B (Girl)	40	\N	2026-12-21 17:45:02.389279+00	\N
dd48156f-6ca1-4d74-b274-88fb2aa70182	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	Boy & Girl	40	\N	2026-12-21 17:45:19.106688+00	\N
c973760b-38ed-49bb-b1a3-84407726ccaf	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	A (Boy)	40	\N	2026-12-21 17:46:21.759742+00	\N
89a88239-7be2-4cf9-986d-e1804a600832	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	B (Girl)	40	\N	2026-12-21 17:50:52.440541+00	\N
c931f91b-a6a7-4223-838a-d671fbf897fc	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	B (Girl)	40	\N	2026-12-21 17:49:13.119381+00	\N
632675f7-c3d6-4902-a7e1-eea794bbb29e	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	A (Boy)	40	\N	2026-12-21 17:51:20.946926+00	\N
a04f562a-ecc0-4e2a-b748-1cd6ca40ca2a	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	A (Boy)	40	\N	2026-12-21 17:51:37.339116+00	\N
8d865f01-ab2c-428f-bcf6-57b32dba0321	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	B (Girl)	40	\N	2026-12-21 17:51:44.422115+00	\N
ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	ab577941-cb89-4c24-80cb-fd9ae90fceaf	B (Girl)	40	\N	2026-12-21 17:43:17.210489+00	\N
f1bd4360-25e6-4bf1-a16c-e8fec65f4230	ab577941-cb89-4c24-80cb-fd9ae90fceaf	A (Boy)	40	\N	2026-12-21 17:43:03.869388+00	\N
2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	050ecbc4-9b09-4cec-a926-e405dd8cec42	A (Boy)	40	\N	2026-12-21 17:41:46.378155+00	\N
\.


--
-- Data for Name: sibling_groups; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.sibling_groups (id, group_name, created_at) FROM stdin;
\.


--
-- Data for Name: staff; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.staff (id, organization_id, user_id, employee_id, name, name_bn, designation, qualification, experience, dob, gender, nid_no, blood_group, address, contact, email, photo_url, salary_category_id, salary, role, status, joining_date, created_at, updated_at, resign_date, resign_reason, father_name, mother_name, village, post_office, police_station, district, bank_name, account_number, phone, emergency_contact, remarks) FROM stdin;
\.


--
-- Data for Name: staff_attendance; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.staff_attendance (id, staff_id, date, status, remarks, created_at, check_in, check_out, academic_year_id) FROM stdin;
\.


--
-- Data for Name: staff_salaries; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.staff_salaries (id, staff_id, salary_category_id, basic, hra, da, allowances, personal_allowance, special_allowance, other_deductions, effective_from, created_at, effective_to, is_current, version, created_by, updated_at) FROM stdin;
\.


--
-- Data for Name: student_attendance; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.student_attendance (id, student_id, date, status, remarks, created_at, marked_by, marked_via, check_in, check_out, academic_year_id) FROM stdin;
\.


--
-- Data for Name: student_enrollments; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.student_enrollments (id, student_id, academic_year_id, class_id, section_id, roll_no, enrollment_status, enrolled_on, promoted_from_enrollment_id, created_at, updated_at) FROM stdin;
3970ec04-ade8-462c-a29b-018272f56fb9	1b959517-bf70-4c67-9186-4bfee53d1e11	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	1	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
45896692-eea2-48f7-afee-859f7ba607c1	6215f5a2-8b9f-4dde-94f7-937e571cecb4	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	2	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
8c42f0c0-fb20-4801-bbfb-4531298d1d84	f0c0453a-aee1-483f-a663-00fda0301778	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	3	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
792ce968-3259-4590-84f4-c521e6fa02ac	526da4dc-016f-4e50-ae71-cb3badef036c	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	1	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
19808e9d-6270-4af4-a742-34c42669f7c0	25d05494-479a-4b6d-a3e5-9611ca16801c	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	1	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
db58b529-7282-4d23-9829-f4de7b30a7ce	27373886-f494-4476-a2cb-5e82e7845993	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c973760b-38ed-49bb-b1a3-84407726ccaf	1	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
9b82f75e-81bc-4c9b-bffa-37aa64ba891e	fa7a06d0-1314-4619-baa6-152be48e115a	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	2	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
0dbd2e7c-ae87-4fce-b29b-dd4d038fd046	ca5d794a-5ef2-49f1-abda-665beed75f05	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	4	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
469973c6-d2c5-4fcd-acd0-ec16d9dbb4ae	535e4088-ce5c-40ae-92bc-edb6fd0860ba	df0d6715-a9cf-402f-976d-267bb2d280e1	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	a04f562a-ecc0-4e2a-b748-1cd6ca40ca2a	1	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
f0abb966-4a4d-4004-b5b6-0435b37eb36d	46370f6e-6e22-4dd7-b5e3-96b7bc8aea56	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	2	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
dcd1cc7d-bc06-4b2f-81cc-0d0177884917	d74b7858-e0de-4adf-beba-bbf752c2f998	df0d6715-a9cf-402f-976d-267bb2d280e1	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	89a88239-7be2-4cf9-986d-e1804a600832	1	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
c80e8cb3-bddf-4724-83a7-86fef7be174d	301f56d6-32ee-430e-a65d-2028bd9784ac	df0d6715-a9cf-402f-976d-267bb2d280e1	294102be-d5dd-430f-b4e5-8b38839f72f2	03f89d59-e3e7-4c28-a59e-6a6817d1f0ff	1	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
2b8f940e-0d10-4384-9dbf-42ea7b482e4d	d995cc1f-2472-45d7-b53b-4ae9ae36b92c	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	1	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
85614806-338c-4a1b-8b71-30c27d96ab96	7b20b294-4416-4e10-b544-f11ee9f9f69f	df0d6715-a9cf-402f-976d-267bb2d280e1	294102be-d5dd-430f-b4e5-8b38839f72f2	03f89d59-e3e7-4c28-a59e-6a6817d1f0ff	2	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
4159e700-eef5-4069-81ad-353ad9d82a7b	ac135157-6a70-401f-9644-055f8cac62ab	df0d6715-a9cf-402f-976d-267bb2d280e1	294102be-d5dd-430f-b4e5-8b38839f72f2	3ee50c5e-4fc4-420c-8069-1da056fdea32	3	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
91a490a8-00bc-4f0b-be63-7815bd06c747	eb41c6a4-33f4-48cc-9b4d-e94bb8f2430c	df0d6715-a9cf-402f-976d-267bb2d280e1	294102be-d5dd-430f-b4e5-8b38839f72f2	3ee50c5e-4fc4-420c-8069-1da056fdea32	4	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
89c137ca-af8d-45c6-b2ea-3b49cd5869e5	c762ec73-6a93-4b5b-8c8b-6882e11f40a2	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	5	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
44dc53ab-af8d-4aab-8f25-88ad3845493a	78edf60e-8177-46db-934b-1284f7549286	df0d6715-a9cf-402f-976d-267bb2d280e1	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	2	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
35c93239-f2f3-4b2d-acd4-58d9edd8dbdb	9292ca02-70a7-46f0-a751-818a9ec11401	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	baa38fc4-96dd-4346-a56a-2b5b5b79fab8	2	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
0055ced6-f2bb-4013-92f1-931b06d60860	e22032be-1d27-41e9-868b-118ac131b46b	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	baa38fc4-96dd-4346-a56a-2b5b5b79fab8	3	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
a8dbcdf4-6a5a-4f8d-b916-d963bcaaac9a	fdd5750c-bffa-45b9-98b0-e2edb64b66a5	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	6	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
47e1aa3c-689e-4334-b4be-66b61c5d9510	cc4fc833-e107-4971-87eb-8ff871c104ab	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	3	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
48b53e7f-d9d6-46fd-aa53-bb0e2619814e	a868e400-ee69-454f-8811-7b255c346cb3	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c973760b-38ed-49bb-b1a3-84407726ccaf	2	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
1105130a-ef06-4fb5-ae29-c2df184befc6	03f3d4ea-e629-4500-86d5-d1005a03781d	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	3	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
072fcee0-45a5-413a-9b43-d86008a698b7	1576d6bb-abc6-49b9-9738-e6a95be9a6ac	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	4	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
16a2b3b0-8781-4493-aa01-51bf5c5f26ca	340eb530-ab04-4c95-94bb-2d1394b8579a	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	4	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
c804f22e-98e0-4d6d-b073-996561eb2dd4	170633f5-4f94-49f3-b8f5-61c89474cdd3	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	5	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
65be7bf2-6b1a-46d3-a3f2-e27fed6237c4	e62e7dad-96ed-4459-aa3b-0e79434aa05f	df0d6715-a9cf-402f-976d-267bb2d280e1	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	89a88239-7be2-4cf9-986d-e1804a600832	3	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
ce235b8e-7ee1-4599-9ee0-7f3ee3e3a279	c543ddd3-667d-4fa4-930c-4abdba13f653	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	7	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
e1c4172d-4795-4dd4-92bf-4d96c3e9cffd	325b5799-f6d4-4624-a18f-824a9fbdfd91	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	4	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
d2aa38b5-3cfd-4e97-b735-35120734b548	9f6ee9c5-4ea0-4de8-a4f3-e7550525a069	df0d6715-a9cf-402f-976d-267bb2d280e1	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	4	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
34448fb8-fe98-4446-a434-bf93866f2d51	8a76d3bb-0305-4df6-abab-d8370166cff3	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	baa38fc4-96dd-4346-a56a-2b5b5b79fab8	6	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
26fa00ce-83d5-4b56-abb8-7d66dccb6a1d	2b8f71b3-5ffa-4665-bb67-e48ec1bac564	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	7	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
89d8f15f-1bcd-47f9-973e-32c819f4960a	069dc63a-e2e2-46d9-8af2-517a2175a25f	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	8	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
11cde01b-e2e6-4abc-a35e-57ff8e9101bd	fefc35e7-a983-4eb5-ad33-d46514ef7405	df0d6715-a9cf-402f-976d-267bb2d280e1	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	a04f562a-ecc0-4e2a-b748-1cd6ca40ca2a	2	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
c0903f86-ee2f-4a8e-ab42-25509aa3c1ea	ba7da57f-2dd2-401f-952f-62947bfa62bb	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	8	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
82f87fb2-9dc4-429b-8f38-74271d241204	fbdade8f-6cbe-4290-9e36-3d03c8169b99	df0d6715-a9cf-402f-976d-267bb2d280e1	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	a04f562a-ecc0-4e2a-b748-1cd6ca40ca2a	3	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
b3f38ce5-0246-4dd2-b567-6666c38b511b	88be06fc-940e-4265-b8d2-d98918890e75	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	9	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
a0244ad0-8f29-433c-9621-ddd23cf1922f	9f1f29d9-4de3-49ad-9c70-855579c0b1b6	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	3	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
4deae462-48b9-443a-a8ef-71c6b515a627	63e49473-0a84-46e5-b049-f89b8c458e96	df0d6715-a9cf-402f-976d-267bb2d280e1	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	8d865f01-ab2c-428f-bcf6-57b32dba0321	4	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
818d4c8d-c966-4e12-ae87-20e083320791	1e921466-eefe-4859-94bc-977998ee6967	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	4	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
5bfd31cb-3f0f-4dee-8cc2-6f4d1e2a68b7	1d788056-4926-4512-9c4c-ba54678968ff	df0d6715-a9cf-402f-976d-267bb2d280e1	294102be-d5dd-430f-b4e5-8b38839f72f2	03f89d59-e3e7-4c28-a59e-6a6817d1f0ff	5	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
7f15bd3c-ac36-4723-b8b8-c9c6b5380ecc	056f6cfe-ed16-48d7-8493-6e1c6fc83314	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	baa38fc4-96dd-4346-a56a-2b5b5b79fab8	10	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
a9503d0b-f2c9-4dd7-937a-4c8e3683e94f	34879123-d77a-4e4a-97a7-a261abcd4297	df0d6715-a9cf-402f-976d-267bb2d280e1	294102be-d5dd-430f-b4e5-8b38839f72f2	3ee50c5e-4fc4-420c-8069-1da056fdea32	6	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
7768fa01-e04a-45b7-9904-c9a035ec6c94	ca793605-dc79-4c91-afd8-bdb322629ebf	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	5	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
b87a4ba4-a629-4b18-bcc3-5555eb9d72e9	f0974bc9-6dfa-4dd6-b026-5383ac51d692	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	6	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
1e7d384c-0acc-4222-9e94-8ddcb46dacc8	d807d59b-24da-4ca8-8866-c20df30afd34	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	7	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
65da1f26-2444-4a6a-9b69-8ca7f6c0f396	c25462fa-aa82-4183-bcd4-f3d485ea6105	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	5	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
bbc8362b-ac83-43ad-a81b-931fad755093	8a4ef170-3ca6-410e-bbab-6c9eb4110fc1	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	9	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
7b0b9a01-b82d-4fff-b74c-68750faf9101	cf08c59c-bfd7-4196-a430-fd8ef6e9057e	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	10	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
c22be34a-0c5a-4861-aed3-d2046cf21d0c	149572f0-a1be-47c1-9555-a58f2949f936	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	8	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
c867666a-eb87-495b-a276-7e2a539a755f	8a9d1313-12cc-4b29-8f00-49d6bae6eac9	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c973760b-38ed-49bb-b1a3-84407726ccaf	5	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
3864a771-9a23-4fa0-a91c-3f0e97c416e1	aead128a-b88c-4221-b5f9-cfef47ba0119	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	11	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
6c4f74c6-0a14-4f2a-ac83-2463689acd1f	f6947544-b2ca-47a0-9fae-5eb09ea3615f	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	9	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
e7975e23-f5a2-485f-abd0-f77fefe7edd2	061d9c77-32d9-44b3-bb90-af0781a1d59e	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	6	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
8193fcb2-cc45-4bfa-b4fd-9c6b1396b135	1bf5b70c-73ba-42ea-829a-ab5e61dfdca7	df0d6715-a9cf-402f-976d-267bb2d280e1	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	89a88239-7be2-4cf9-986d-e1804a600832	5	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
6a5e0e2f-ed1b-4f39-891e-d1ccd67315a0	e01556ff-1d87-41bf-9f37-70ba1e52ce67	df0d6715-a9cf-402f-976d-267bb2d280e1	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	89a88239-7be2-4cf9-986d-e1804a600832	6	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
5b50369b-9fa8-4fff-a14f-c6c39cfd833d	662d62f6-d5d9-42f8-b5d9-c656cef4508a	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	10	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
b4078701-9eb0-4206-93b5-938590862505	29e4d487-1276-419f-abf0-c138196a439d	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	11	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
f44af541-75ad-4e44-b719-ab35381d12ec	79de39d7-4b3e-43d2-aadd-ac5a5dce948e	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	11	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
878e9132-b322-4ac6-aa65-362bd3dbcf8c	12eddf63-6ade-42b4-bfd4-d29b9aaf3e17	df0d6715-a9cf-402f-976d-267bb2d280e1	294102be-d5dd-430f-b4e5-8b38839f72f2	3ee50c5e-4fc4-420c-8069-1da056fdea32	7	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
43d9459f-bb6e-44d4-b202-52d38d976af3	f72bf37f-3cfc-449c-91db-2ab80b7e7079	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	12	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
040c9043-a27a-47f5-ab3f-d056f728aabc	54cf7cd3-1b7a-4908-9ade-45bfd24a3c8d	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	13	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
1ce73b4d-c9db-4758-9963-45efd4708c1b	645c35c5-3549-418c-9c27-13a7e4b57567	df0d6715-a9cf-402f-976d-267bb2d280e1	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	8d865f01-ab2c-428f-bcf6-57b32dba0321	5	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
30d5e96d-cd77-47d0-a95b-643521bfdfcc	8848c571-89a5-423e-9b9e-3c0bddd55fa7	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	12	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
94f9f5ce-4ea5-4c15-b033-7ea802420b39	dacc7fbc-65d4-4eb7-84b5-0a4dd6db4de0	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	14	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
fa2f976f-e589-4709-a4f4-48b81aad8680	7d1a5107-5661-491b-9505-9847c25e2805	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	baa38fc4-96dd-4346-a56a-2b5b5b79fab8	13	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
4cbfd044-3b1a-4111-bea7-6d91c8e3c40d	5d0b7b7c-553e-4da6-88bc-9833ba2f43b5	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	15	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
46d2db8f-a26e-44f3-8038-e9dfd524cf84	63f01757-2093-4e89-8e09-eff522ac1d92	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	14	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
e618b3bb-aeed-48f7-91b9-c6f56e76a6d1	06064d29-fb08-4f17-9c07-5408aaaabfdd	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	12	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
abcdefa3-fc45-45d8-9f2a-5e8a998799d7	e8a4a84a-3016-4d1b-a0c2-190eeb958b95	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	13	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
ec656b50-98c4-4c16-83a7-0a4019ea24cd	bca2b3aa-9d18-4c76-b047-2ce6feb7a160	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	16	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
4074a27c-bfcb-40f4-8b55-47d8253f78ff	681d4256-73af-4c9a-a661-e5348180fb65	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	7	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
c5679a60-518c-4d10-803d-510b667709b9	57e9a849-fc57-42b7-872d-942010fca04d	df0d6715-a9cf-402f-976d-267bb2d280e1	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	8d865f01-ab2c-428f-bcf6-57b32dba0321	6	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
36f70e61-ec07-4a01-a5ec-22129e261da0	eb6a1fa3-bf2e-4e47-b626-9b3a89654d8b	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	17	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
80a2c81a-870f-4271-925f-72a4792b37d8	001c5200-32fb-448c-a9f4-66b269f53856	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	8	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
ca0704b7-fcd3-46f1-892e-b1472f931c0a	fbfd85d4-fcd9-41ac-aa6b-bf63459b915f	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	18	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
14abbe1c-52f2-47a3-a9f7-a1d36d7fd335	6e359539-ec15-4dd2-8423-ddbf696dd13c	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	14	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
ec06ddb5-9532-4af2-adb6-ba5a46112e9e	601176f8-8406-4bda-aae2-6490fc166d25	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	19	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
f591a5ab-66f8-4656-ac59-322314e9dcf0	1fd46a2b-cdb8-4091-b4a6-d8d2eea8af21	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	15	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
f61a10f5-3bf2-49d2-bef7-510a42f5dbff	e62bcfe1-02be-49ca-8302-df179fb2ad81	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	15	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
617b92aa-7c21-42d6-b127-3b146f6f1963	aec61267-d327-4d29-86b4-be50287c375a	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	20	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
68bacc15-9ef6-4faf-9b36-611970a4fdd9	1e69b285-ddf7-4d63-99f9-1b243e664649	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	16	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
90903c40-2f32-4f08-aa8c-8ba99290f3db	7519cb38-4f52-49e2-9918-55ad1c97517a	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	21	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
58f131d8-9de9-46e8-9f79-566b83331a71	f747db3f-e2e7-4f2e-b439-6639e875d87b	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	9	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
c122f0e6-a810-44ca-8764-0b64cef86b70	0b52a49b-e1c0-4c85-a38e-69235e583855	df0d6715-a9cf-402f-976d-267bb2d280e1	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	89a88239-7be2-4cf9-986d-e1804a600832	7	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
1e147f93-e17a-4d64-9f85-c63b3ef26bf0	a2b79ca1-8ea8-4b8f-972f-95077345895e	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	17	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
6b5b0d3e-0ae6-429d-a801-18dbd389e6a3	9d648d7a-6ed4-4655-8d5e-21bd29c8f82b	df0d6715-a9cf-402f-976d-267bb2d280e1	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	8	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
672f7779-9939-4c8c-a494-f13e066fddca	59548241-17a9-4437-8cd7-030924477009	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	18	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
3c3c007b-86ef-4734-a5fb-a7664d99c18b	39630ea5-5f6b-4dc3-859e-ab169fcad850	df0d6715-a9cf-402f-976d-267bb2d280e1	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	a04f562a-ecc0-4e2a-b748-1cd6ca40ca2a	7	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
b9cef171-c43a-44cc-94bc-ffd3608de456	b3f96438-cd3f-4849-9976-84a0ac0ab8fe	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	19	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
c068e538-c8af-4b6a-ae9b-1aba77bc9d81	47f33301-f1c7-4b75-891d-3f8c696b1cbf	df0d6715-a9cf-402f-976d-267bb2d280e1	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	9	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
736304b0-c88f-4a52-a4a2-c0dd0163ea66	ca8e163c-7966-42e4-b27b-735213d98b6d	df0d6715-a9cf-402f-976d-267bb2d280e1	294102be-d5dd-430f-b4e5-8b38839f72f2	3ee50c5e-4fc4-420c-8069-1da056fdea32	8	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
a3646284-b339-437d-9da1-2588a69b7a5a	84dfec39-8e48-4eda-b19b-626cccf31cd3	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	22	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
f4865363-1a66-490a-9e84-3d02cc917676	75310822-632a-4de2-954b-d60a959ff2da	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	6	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
8353d43d-4e21-4673-b69b-bd6ef83c9227	9c365732-3fbc-4159-9918-a4ee1e205c82	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	23	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
53b28c20-80bc-4780-b8c1-49450710941e	5c209bee-005b-4b8c-9ba1-e6d8d6d18f5e	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	7	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
625ad6fd-bff2-4740-a985-1cdb925e9896	d94d254d-6982-4725-8683-f497113c483b	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	16	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
b7d20049-ad2b-4e19-9966-b80673ec581d	cb54ca1b-4342-4105-a646-cb9129df7024	df0d6715-a9cf-402f-976d-267bb2d280e1	294102be-d5dd-430f-b4e5-8b38839f72f2	3ee50c5e-4fc4-420c-8069-1da056fdea32	9	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
2f4ac189-eeb1-4693-8a22-00311dc4f872	4c894a90-d57b-4264-b1c1-d90ff826b476	df0d6715-a9cf-402f-976d-267bb2d280e1	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	10	active	2026-12-23	\N	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00
2bb572a6-a2da-422d-bae2-b6a3fd0e183a	65c40e52-d6c7-4f2a-b7c3-e39bafe0aa9c	df0d6715-a9cf-402f-976d-267bb2d280e1	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	11	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
a109c6a3-f232-42f2-9f98-caa2c5b7b9da	77051509-8361-42d8-bdb0-20b4dbdf5055	df0d6715-a9cf-402f-976d-267bb2d280e1	294102be-d5dd-430f-b4e5-8b38839f72f2	3ee50c5e-4fc4-420c-8069-1da056fdea32	10	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
530cc550-e0bd-4014-a8a1-bfed9673198d	99e799b4-15d7-4aa9-b63a-093e373f0770	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	8	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
5b6f3836-7530-413c-a599-737ba2167f1b	8a336579-22a3-40d7-9296-64c49537e92d	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	10	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
7c4b76e8-6b9f-44b7-933b-40b18386ba78	e82e9d86-a0e0-4810-a04d-04fad2acab0b	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	9	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
b90afded-bc2d-4791-a53d-40d80f78b023	afa747f9-292b-4856-80c0-38d3df300c57	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	24	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
8d5f35a9-2cf0-4a0f-99f1-531c8e6d75f5	68be05b0-26b9-413d-9e2d-4b28f9845980	df0d6715-a9cf-402f-976d-267bb2d280e1	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	8d865f01-ab2c-428f-bcf6-57b32dba0321	8	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
4c11b6ce-d6a2-4da3-af5a-71841145f0e6	d2ae4bfb-511e-4bd9-8234-47c1e8a152ba	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	10	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
601fe751-ca08-4dde-84c0-4b1f2a455003	6c7f35df-eba6-4419-822b-2a78b97e6288	df0d6715-a9cf-402f-976d-267bb2d280e1	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	89a88239-7be2-4cf9-986d-e1804a600832	12	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
7ee8327e-a69f-4370-805b-0ca2109c00f8	93997053-d0b6-4aa9-9ff1-64d681780264	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	25	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
3e92b912-4f03-4708-82d5-1e84e3c33863	b18823c7-ec63-471d-86b8-ab9ca64e7907	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	17	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
bab150a1-2327-4ef2-8c7e-74b77bde6d82	975212a7-c07f-4293-a8af-31f77833b9d4	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	11	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
9586f8ad-6b90-4caf-9144-b0c1758106ca	9e0853e6-2500-46aa-8759-9a39f35c3ffe	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	26	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
5c00c65e-0ecd-4f6c-9724-112d5931e558	4a63366d-2286-4487-a248-5fa928be2081	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	18	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
5188d64c-706b-4745-82a2-57172309a93c	a64aaccd-7562-43e4-9764-90b5520e41d2	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	11	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
955cfd40-a756-4cd7-894c-51ae239f8d2f	fc28ef3f-72b4-421a-b611-e801970c4bcf	df0d6715-a9cf-402f-976d-267bb2d280e1	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	8d865f01-ab2c-428f-bcf6-57b32dba0321	9	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
2825cf4e-3479-4c5d-a7e6-06a943eec631	ca489b61-c18d-4425-a781-0e17d5067c4c	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	12	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
4548baca-db5e-4d86-b625-4b1bc904e14c	3c3fd423-2556-47a6-b41c-ba8056efee78	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	20	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
7d677451-1d5c-48eb-93e5-1da39dabe26a	1ae4b06a-f01d-447e-8519-d9aa056a81b2	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	12	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
aaa1e664-01cd-4a53-b61d-92340dd41adc	9d988e3c-a236-403f-9e87-3fb348eb218a	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	21	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
55268b59-e682-437d-8107-b04c6e5d634c	cd886d2d-87ec-4bc1-b37b-dd84fc0ff7d2	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	13	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
7d8af9fe-97fe-417e-8e10-2aceda0fc472	d9b13052-e733-4194-b2a1-10b2751cd786	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	22	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
13b3ddfb-31c5-479f-a798-9272916acedd	6cb14122-449d-47f1-a2d2-42b6be8201e0	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	23	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
942e7cd9-88e0-406a-9107-ba20a9b39fdc	beacfa15-b397-4ab9-bdf3-f2d50cf75ee9	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	13	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
da36a048-c3cb-40e2-8e90-24043e1556db	57ad56ad-daa7-4dc4-b54e-f991b264b1a0	df0d6715-a9cf-402f-976d-267bb2d280e1	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	8d865f01-ab2c-428f-bcf6-57b32dba0321	10	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
e8f706f9-a0c8-42e4-b165-bbbd296c31c7	de07f71e-e278-4aed-91b9-ecc41e6ab5e5	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	14	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
fc93702a-a421-4a70-924c-f79a4ce57c96	018ced94-d65f-4e13-8c79-fbbf1d3e8fb7	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	19	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
94c3506e-8501-4811-927a-9296a7354ddd	dfcb3a22-6eca-457e-92b2-458410a44230	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	14	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
cd727851-c575-4e6c-b081-9487946cd2a5	6bc4f59f-4229-40d3-ab70-38eb6bca2c66	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c973760b-38ed-49bb-b1a3-84407726ccaf	15	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
a95bb5b6-ba23-4463-b30e-9ba0df72c4cb	b4d9ae71-bc06-4266-9ab0-bb65a1726828	df0d6715-a9cf-402f-976d-267bb2d280e1	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	13	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
399657fd-a684-40d7-99b3-da327121b521	a4cb6341-f13a-41be-9967-f459f7e2512b	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	16	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
56c8becd-836d-47b1-b186-52870fafc610	f5a4a8e3-4ed2-462a-aee2-5e54daaa7d2b	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	15	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
e66d9da2-77b8-4b32-bd74-483cd9d022e4	c8a7cf3a-e29e-4afc-b2d0-ecd450f86724	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	27	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
4e799a43-3213-4784-9565-3ace04c353de	d20729b8-00b2-4aa6-ab7b-5dbba8fa1904	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c973760b-38ed-49bb-b1a3-84407726ccaf	17	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
eca8b578-1f93-41fe-b09c-a66ac1502458	58d03702-a31f-4b42-a4e1-96a84f3afd52	df0d6715-a9cf-402f-976d-267bb2d280e1	294102be-d5dd-430f-b4e5-8b38839f72f2	3ee50c5e-4fc4-420c-8069-1da056fdea32	11	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
9aefb164-6bf4-4bd2-a9dc-d8ce4f5a412d	b5a60d18-304a-41f4-88f8-67327e58cdaa	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	24	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
58f2c860-064f-41ce-bce0-f4820bdbb420	d013fc7f-46ac-4eb2-8666-6b96865212e9	df0d6715-a9cf-402f-976d-267bb2d280e1	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	14	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
d21372b0-c3be-47ba-b0c2-468a8874b746	3461d082-0549-44d5-887e-13815c54993c	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	16	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
538b6167-461d-4e79-9a56-0b62fe814d48	4d7c6fc6-41d4-4b6e-ba1c-9303d1bdcb4f	df0d6715-a9cf-402f-976d-267bb2d280e1	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	15	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
4fda3f77-7c91-4027-b0aa-b9a86d0be9e8	3c97ffe8-823e-4cc5-ad71-e978bbb4b2ac	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	25	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
665e4454-8e91-4861-b1e7-882a81cb38c0	02b32135-b085-4b05-a133-3838caf59341	df0d6715-a9cf-402f-976d-267bb2d280e1	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	8d865f01-ab2c-428f-bcf6-57b32dba0321	11	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
fe0269e7-bdcf-4639-9a93-7b935a40ecbe	4128b790-cb11-439d-ab3d-a36f19df24ff	df0d6715-a9cf-402f-976d-267bb2d280e1	294102be-d5dd-430f-b4e5-8b38839f72f2	03f89d59-e3e7-4c28-a59e-6a6817d1f0ff	12	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
9c594a69-bd25-4625-b2cf-aaa01ce287da	d9147b91-2469-4730-9a32-c57fdd39bbe3	df0d6715-a9cf-402f-976d-267bb2d280e1	294102be-d5dd-430f-b4e5-8b38839f72f2	3ee50c5e-4fc4-420c-8069-1da056fdea32	13	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
c0d514e8-f1db-4617-963a-188feac0e753	c712de77-41c9-4ab5-8da9-d351cc501366	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	18	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
1e450305-21bb-42f7-b403-3dee9f796f56	40c601d8-4221-43d3-a680-03c0160d28fa	df0d6715-a9cf-402f-976d-267bb2d280e1	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	a04f562a-ecc0-4e2a-b748-1cd6ca40ca2a	12	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
b6d761cb-a586-4139-bdef-ff0788549238	acb95e80-e253-427e-9e26-58b697524d7c	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	28	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
6acc8d05-2d73-4d66-ab79-b5fbddff34a0	c4b367f7-e15b-4e2f-9a25-764e30e4629f	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	29	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
4bd89b33-02d2-4231-a6f7-e89858f04b2b	0c4f1a74-821f-4962-9083-dff68a7537d5	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	26	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
20475822-756c-40c6-803c-425d97629c1b	f6081819-febb-46e8-9e35-b206bc8c2093	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	17	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
99a9f31c-b097-47b2-b1a1-55735c088bbd	bc87deac-b5db-4919-a6f0-3d49f68272e9	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	18	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
4eb98efb-7bd2-435b-8a57-8dac059f2033	d4de635b-d89c-4efb-b512-8707ced9d936	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	19	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
5043bd0b-13bf-4311-a497-febad7612ce0	bf519090-1f0e-4b27-ae04-3a00821a88c3	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c973760b-38ed-49bb-b1a3-84407726ccaf	19	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
a397523e-717a-4180-b550-616632681337	76125a98-97ac-4ac4-837c-c20415027f5e	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	30	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
86c05200-8a79-41a9-bc8c-056dc10d8f9e	57440c61-eacc-41d6-91a4-62f14cbd3b94	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	20	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
e5db8314-8623-42a1-b38e-cbbe2c364df5	d97d162b-e52a-4dbb-93c2-7967f0c1322b	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	21	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
fc6db7bb-7406-4ac2-b080-4cae9fe65003	5a552db5-df63-4106-901c-f8ef54402cd6	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	31	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
ac031ef8-bd44-4fac-8f8a-45cd1a384cde	e5054758-af9b-4f6a-9229-26e41a937e39	df0d6715-a9cf-402f-976d-267bb2d280e1	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	16	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
0a4667fe-1cf3-4c71-b8c7-a8fefea86fd3	d604792d-8adc-41ca-851c-8a31a7086317	df0d6715-a9cf-402f-976d-267bb2d280e1	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	89a88239-7be2-4cf9-986d-e1804a600832	17	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
113c7d49-7164-40db-82cc-bad8cff2dc65	46ea2a6e-cd8d-4eec-a4c7-0700dbee601a	df0d6715-a9cf-402f-976d-267bb2d280e1	294102be-d5dd-430f-b4e5-8b38839f72f2	03f89d59-e3e7-4c28-a59e-6a6817d1f0ff	14	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
807a26ab-a347-40b6-82f8-74a4d72554b0	32915e06-d85c-4b44-8859-10ab0fdd3be5	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	32	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
9b53cb6f-ace0-4cc1-872c-9f291ac07a23	81bec67e-ea74-4b18-9bac-4e4828de97c5	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	33	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
4032755e-6541-490b-9634-5b73d26eb56a	21fb4720-7355-46db-a554-23a42aa2e815	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	27	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
b46cdab8-e679-4e4e-a033-9012276c7438	a34b5178-9f4b-4dba-a4c5-9071b7311ee6	df0d6715-a9cf-402f-976d-267bb2d280e1	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	89a88239-7be2-4cf9-986d-e1804a600832	18	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
38a3f5ad-ae98-4622-9e45-e8b6caa29e8e	f7320f3a-7423-4881-8fa6-d0e4fbe16a51	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	22	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
cf94342b-30e9-441c-8b71-a69365c25a66	088def49-0b29-4cb5-b5aa-481645ea9814	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c973760b-38ed-49bb-b1a3-84407726ccaf	20	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
a04d4edb-e5ce-4b1a-9d9a-5efd7bf9ff42	22d1ccd6-526a-421d-888e-064f26dc5034	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	23	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
67718268-fc8e-47de-b085-dd8fd9a4e223	fb23ce50-37e7-469e-82b2-f29187effccb	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	20	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
bfc5017b-1415-4fda-b1f2-8dc3d994be99	5b53415b-e1e3-4e50-ac1d-1c1f265ce763	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	21	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
399ff29f-028d-48b7-8bd2-ddb2cbc29277	7891b79a-a80d-4d49-828d-b9c4e4f1e423	df0d6715-a9cf-402f-976d-267bb2d280e1	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	8d865f01-ab2c-428f-bcf6-57b32dba0321	13	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
6f138106-8036-4216-a005-78aed52d5f18	4420f43f-a9a6-42dc-8cb3-4ff9a20c5b29	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	baa38fc4-96dd-4346-a56a-2b5b5b79fab8	22	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
2a9cdecb-7050-45ad-8a84-497405116b68	982a088e-e8a0-442c-a19a-099c03e80edf	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	24	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
ee67c31c-92a9-4f92-82df-2c28f2d07640	9481c967-2da1-4ed3-995c-139b2d063a46	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	34	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
ade2c188-4a97-48a4-b054-008ebe1cc825	68fa3936-c8ae-4c41-ac9b-981fdf5cd72c	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	28	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
1ff4376a-be2c-4198-9baf-6cf1b5df14df	79d76ae9-b669-4ff8-98b4-eef6ba423aa1	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	21	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
0b73ad0c-fc43-46f1-97d2-f49199f2f298	0b7195df-bf32-480d-9a37-167d9e2575ca	df0d6715-a9cf-402f-976d-267bb2d280e1	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	a04f562a-ecc0-4e2a-b748-1cd6ca40ca2a	14	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
a4dda212-2be3-40af-bd1d-22dca485a48a	732e66b5-7964-445a-9ca6-c8a368ac8691	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	35	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
ffd7583a-f95e-42df-9e42-75566b697b3f	3f7361d5-8311-457d-b0bd-63357274640d	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	25	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
58d41e0b-b88b-4997-bb9f-a43d41629fcf	ffd579f4-049e-474f-acf3-4ecfd8ef0d09	df0d6715-a9cf-402f-976d-267bb2d280e1	294102be-d5dd-430f-b4e5-8b38839f72f2	03f89d59-e3e7-4c28-a59e-6a6817d1f0ff	15	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
c569c9ca-33d7-42a3-9890-dbb35866074f	b0478449-1efb-4c62-9050-0d9e2838f3fc	df0d6715-a9cf-402f-976d-267bb2d280e1	294102be-d5dd-430f-b4e5-8b38839f72f2	3ee50c5e-4fc4-420c-8069-1da056fdea32	16	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
b0bc8a15-1d05-47c1-84c1-3c4217b2904b	9cffcc9a-b6ed-4b0c-abbf-aef4020da5fd	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	23	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
f188702c-d2c2-4ebe-9b3b-417cc0bcbe7a	0676042b-7744-454b-a398-e1bd3e490ca2	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	24	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
0acd1934-9985-45df-9dde-906940044aa0	21982cf7-1c7a-496e-86a6-ca05f7d79806	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	36	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
285b7c56-9699-440f-9c68-fb9f844ac526	4760ae0a-3671-4367-97d7-c16557b0b5eb	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c973760b-38ed-49bb-b1a3-84407726ccaf	22	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
6ecc5075-28f3-4ebf-aae5-1d3a00386fd8	d20efc43-376e-43c3-954e-f1780c14764d	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	25	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
fa61b564-21f8-47a8-851d-94710e02f220	500e5178-fa99-4396-84e0-d23aabf1ff1d	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	baa38fc4-96dd-4346-a56a-2b5b5b79fab8	26	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
23be267b-bfa5-4e73-8c51-38cee451cf30	05ef2f50-5983-49aa-80b0-41d9076e7deb	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	29	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
cc5e2d6d-a8fa-4ba9-bc25-12ee92c55e47	2be21839-4288-46e4-8059-6f73ccc3e005	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	27	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
30fe5e48-da46-4f2c-bd61-e48c32ad2018	4d2d3dfb-988e-4f64-a61e-1ec8aea8dc3f	df0d6715-a9cf-402f-976d-267bb2d280e1	294102be-d5dd-430f-b4e5-8b38839f72f2	03f89d59-e3e7-4c28-a59e-6a6817d1f0ff	17	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
94f77438-e5db-4156-8f9c-2e692c693af7	0aad4672-a820-48e2-a652-863592a3a648	df0d6715-a9cf-402f-976d-267bb2d280e1	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	a04f562a-ecc0-4e2a-b748-1cd6ca40ca2a	15	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
204517dd-0d0c-4b26-b03d-1db049f875fb	2d4aee31-eeb1-4a81-924d-9dc2c8a013a3	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	37	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
d16d15db-acae-4beb-81a9-96ffad38adbb	5d25a2e4-f749-4ba4-8d8b-e1a5bb7d294f	df0d6715-a9cf-402f-976d-267bb2d280e1	294102be-d5dd-430f-b4e5-8b38839f72f2	03f89d59-e3e7-4c28-a59e-6a6817d1f0ff	18	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
26d41a2a-5bac-4a90-8e84-12a9d9b27963	60da2f4d-ad48-45bb-9e5e-20f20306a494	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	baa38fc4-96dd-4346-a56a-2b5b5b79fab8	28	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
d33a280e-7b33-4821-a173-d7e8792494ae	e502f600-2cd8-4abe-a5ab-de06c47a506d	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	26	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
439dcfca-6a10-4440-8c47-e277a80049c2	1d1b302a-5059-4252-8b92-4c14674f99a4	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c973760b-38ed-49bb-b1a3-84407726ccaf	23	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
7e80ca69-bda0-4245-a535-5421ed98c09b	7cfa1a8f-3ad0-4984-b6ab-e15779fafa91	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	27	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
27264f62-db52-469d-bad5-264ccdc02e9c	59ffd95f-7de2-458f-b260-792663381064	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	38	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
ead2f4f3-6815-4901-98ba-d7923e57a0d7	10c7b459-f19c-46cd-9a1a-c38e93afa46e	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	24	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
43787ada-fca4-4c5b-a540-a4c2fde1d720	80338c49-1f01-4476-9a63-24d50d689252	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c973760b-38ed-49bb-b1a3-84407726ccaf	25	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
6624105a-6979-4e39-a772-b6b79c1297ad	e5373676-d4cd-4c15-a38e-bcdeef693ae2	df0d6715-a9cf-402f-976d-267bb2d280e1	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	a04f562a-ecc0-4e2a-b748-1cd6ca40ca2a	16	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
850827d9-3790-4a9a-b1c2-89ae8cd9adde	a120c8fb-4d64-48d4-8ff6-6179ba7ff29f	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	39	active	2026-12-23	\N	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00
161cddd8-b36a-4405-b366-c0cc4fdda148	d4d17d59-bffd-47f2-a025-6253242a3f2a	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	30	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
bba71e19-6e15-4eeb-b759-42824b7f1ca3	0811dd56-f763-4cb2-b641-5bdb6cd494d8	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	28	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
0d365c70-46fb-48fd-90ad-ed5027429861	8bd011c1-e09f-4814-9abb-1285ab540342	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	baa38fc4-96dd-4346-a56a-2b5b5b79fab8	29	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
2491cc50-8553-4acd-ba19-d4addc43fe56	e7647964-fb74-4993-b30d-e78be4c5c49c	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	31	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
c2acc2f8-47af-477e-8f7a-b97a2a1d47c3	73012f10-421d-4da3-9520-79dfabe241c9	df0d6715-a9cf-402f-976d-267bb2d280e1	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	19	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
9eb4f4eb-c368-41c7-9e12-476d60f83864	5cdd7810-8a92-4eba-9c5c-2aa5c6c5f0db	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	40	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
ca703659-e61d-4d71-9e4d-63b85d55462b	58cab1c8-52f9-41f1-9367-bcaa502619d7	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c973760b-38ed-49bb-b1a3-84407726ccaf	26	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
b4a56c0b-159b-4e65-a9de-569513be5e9a	08ff35d6-440b-48d0-9f80-82d5fc0d401e	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	32	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
303f082b-e356-4395-a075-856be45eda75	4f7e060b-ab58-49c1-b05c-1fd509622965	df0d6715-a9cf-402f-976d-267bb2d280e1	050ecbc4-9b09-4cec-a926-e405dd8cec42	baa38fc4-96dd-4346-a56a-2b5b5b79fab8	30	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
a0fec263-b5b3-4531-bb71-7c8f41051b25	ee7c56e5-3541-4909-8c1f-81ef70f608a0	df0d6715-a9cf-402f-976d-267bb2d280e1	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	8d865f01-ab2c-428f-bcf6-57b32dba0321	17	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
1a829334-08fa-41c0-bd84-d02e581036f6	ec795ee2-6d46-4f09-9d88-74bf8e121b11	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	27	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
35f8c2de-e2fb-469a-bb28-eee6f5c9453d	14414cf7-7aa9-426c-88ca-fe2bcd05a0ae	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	41	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
7ea6bab9-03a6-451a-8f65-2a97faea0e31	642cee6e-990a-4c17-99f9-193888292a76	df0d6715-a9cf-402f-976d-267bb2d280e1	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	89a88239-7be2-4cf9-986d-e1804a600832	20	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
d1af55df-c252-40e9-b202-2ac5292a6d1c	59636a12-4105-46ac-818f-396b11e0992a	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	28	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
7b2f60d7-2dc5-46dc-b995-1515a02998c1	fcd562fb-b910-4d3a-9f4d-9dc4a5682767	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	33	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
7fd18613-262b-42fd-bfe0-dbdf4c8ac604	89c94e27-713e-4c86-b70e-bdbbc6a3a087	df0d6715-a9cf-402f-976d-267bb2d280e1	294102be-d5dd-430f-b4e5-8b38839f72f2	3ee50c5e-4fc4-420c-8069-1da056fdea32	19	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
e22e88c1-dbb3-47c1-8f13-e5dabf403d93	fdbaa468-4a7b-4795-8fa2-9204a6a98cfd	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	42	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
151badc0-ddda-4bc6-8da4-505ae0e0761e	16a1fc09-b9dc-4b92-a07f-9cf2e47f9c7a	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	34	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
5a56f57c-1e8f-415f-a7c4-b09f7e896ea1	ccba53c7-086e-4279-978c-69f3f86de7cd	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	29	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
5cc3b66b-e569-466a-b915-23e3894a350b	44fb9dda-7fee-4aa9-b2dd-db3af78e25c7	df0d6715-a9cf-402f-976d-267bb2d280e1	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	43	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
e26ddd87-eec2-4fff-8c51-57e8b59fdf6c	f5e53e54-f76d-47bd-907b-56971215c783	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	30	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
65184748-b3b2-4c36-abcb-4fe65adb5593	c161d428-2963-4481-8293-8e297cfe6471	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	35	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
7820a063-af20-47f7-900a-4006f8f6f9c2	a14156ae-1d07-496d-a326-fcfa6f3caf32	df0d6715-a9cf-402f-976d-267bb2d280e1	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	36	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
31014770-da60-4299-8e0d-e0c5f5d04660	5d10201a-9a66-4c4c-abc1-7b1337b64d47	df0d6715-a9cf-402f-976d-267bb2d280e1	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	21	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
ff9c4e38-3f39-49af-b2fc-11b77fa2c1f6	c57eb180-7b08-49a2-811e-18da6534251c	df0d6715-a9cf-402f-976d-267bb2d280e1	294102be-d5dd-430f-b4e5-8b38839f72f2	03f89d59-e3e7-4c28-a59e-6a6817d1f0ff	20	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
35c8a0a9-6530-44d9-b9a8-d2ae83509cb6	d737b4f9-fa7a-4d5a-98c2-aca7f4bec1bd	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	31	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
39154cc9-68fc-43e2-bae7-ac6412fd4b2e	f83f5df1-9328-467c-82d1-d5fb7bba350c	df0d6715-a9cf-402f-976d-267bb2d280e1	294102be-d5dd-430f-b4e5-8b38839f72f2	3ee50c5e-4fc4-420c-8069-1da056fdea32	21	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
793e0e30-43a2-46f2-a295-d2447e8d171d	4b053ee5-1c29-40e1-86b1-dfadf21196bc	df0d6715-a9cf-402f-976d-267bb2d280e1	294102be-d5dd-430f-b4e5-8b38839f72f2	03f89d59-e3e7-4c28-a59e-6a6817d1f0ff	22	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
15b847cc-ea58-4935-bb23-adf2b2a11fd4	21e45d17-4b3a-4942-9a1b-175d7589bebd	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	32	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
5cbe4474-0e69-4efa-b0ef-2f12aec7d043	d92179db-249d-47bd-91e1-bb10922d4765	df0d6715-a9cf-402f-976d-267bb2d280e1	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	29	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
0dc2deaf-6376-4976-afd3-09bb045b1a9b	fe3ea042-f226-43dc-ac7b-a89fb4057443	df0d6715-a9cf-402f-976d-267bb2d280e1	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	22	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
e320f24e-6ffb-4ade-b796-ace3c709b108	4d9f559d-674c-4e5f-a51c-21d5d0a48e58	df0d6715-a9cf-402f-976d-267bb2d280e1	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	89a88239-7be2-4cf9-986d-e1804a600832	23	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
1d53e363-a5fb-4a03-97eb-77de0f673dee	122fea12-9a95-40ff-9063-b85e4668fa49	df0d6715-a9cf-402f-976d-267bb2d280e1	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	33	active	2026-12-23	\N	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00
\.


--
-- Data for Name: student_fee_advance; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.student_fee_advance (id, student_id, category_id, payment_id, amount, remaining_balance, source_academic_year_id, status, created_at, updated_at) FROM stdin;
\.


--
-- Data for Name: student_fee_dues; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.student_fee_dues (id, student_id, category_id, academic_year_id, month, expected_amount, paid_amount, due_amount, discount_amount, fine_amount, status, due_date, paid_date, is_advance, created_at, updated_at) FROM stdin;
\.


--
-- Data for Name: student_leave_attachments; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.student_leave_attachments (id, leave_id, file_path, file_name, uploaded_at) FROM stdin;
\.


--
-- Data for Name: student_leaves; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.student_leaves (id, student_id, leave_type, start_date, end_date, reason, status, approved_by, created_at, updated_at) FROM stdin;
\.


--
-- Data for Name: student_marks_new; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.student_marks_new (id, student_id, term_id, exam_subject_id, marks_obtained, is_absent, entry_status, entered_by, entered_at, locked_by, locked_at, remarks, created_at, updated_at) FROM stdin;
\.


--
-- Data for Name: student_siblings; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.student_siblings (id, student_id, sibling_group_id, created_at) FROM stdin;
\.


--
-- Data for Name: students; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.students (id, organization_id, user_id, student_id, name, father_name, mother_name, name_bn, father_name_bn, mother_name_bn, dob, birth_cert_no, blood_group, gender, particular_disease, contact, address, village, post_office, police_station, district, class_id, section_id, class_roll, academic_year_id, admission_date, fathers_contact, mothers_contact, email, whatsapp, student_photo_url, status, created_at, updated_at, father_nid_no, mother_nid_no, rfid_uid, qr_code, student_group, permanent_village, permanent_post_office, permanent_police_station, permanent_district, current_fee_structure_id) FROM stdin;
e22032be-1d27-41e9-868b-118ac131b46b	\N	\N	2027-P-003	Rahma Islam	Md. Shamim	Fahima Akter	রাহমা ইসলাম	মো: শামিম	ফাহিমা আ:	2000-01-01	\N	A+	Female	\N	01767770180	\N	নাওতলা	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	baa38fc4-96dd-4346-a56a-2b5b5b79fab8	3	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01767770180	01767770180	rahma.skg@gmail.com	01767770180	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
fdd5750c-bffa-45b9-98b0-e2edb64b66a5	\N	\N	2027-N-006	Jui Roy	Horipod Chandra Roy	Joyonti Rani	জুই রায়	হরিপদ চন্দ্র রায়	জয়ন্তী রানী	2000-01-01	\N	A+	Female	\N	01862193291	\N	কাশিমপুর	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	6	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01862193291	01862193291	jui.skg@gmail.com	01862193291	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
cc4fc833-e107-4971-87eb-8ff871c104ab	\N	\N	2027-2-003	Samiya Jahan	Md. Shamim	Farjana	সামিয়া জাহান	মো: শামিম	ফারজানা	2000-01-01	\N	A+	Female	\N	01889157746	\N	নাওতলা	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	3	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01889157746	01889157746	samiya.skg@gmail.com	01889157746	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
a868e400-ee69-454f-8811-7b255c346cb3	\N	\N	2027-3-002	Abdullah Al Mamun	A. Kamal	Mosa. Tohmina	আব্দুল্লাহ আল মামুন	আঃ কামাল	মোসা: তহমিনা	2000-01-01	\N	A+	Male	\N	01671118319	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c973760b-38ed-49bb-b1a3-84407726ccaf	2	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01671118319	01671118319	abdullah4.skg@gmail.com	01671118319	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
03f3d4ea-e629-4500-86d5-d1005a03781d	\N	\N	2027-3-003	Mosa. Taslima	Md. Hasan	Rabeya	মোসা: তাছলিমা	মো: হাছান	রাবেয়া	2000-01-01	\N	A+	Female	\N	01825977614	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	3	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01825977614	01825977614	taslima.skg@gmail.com	01825977614	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
1576d6bb-abc6-49b9-9738-e6a95be9a6ac	\N	\N	2027-P-004	Rakib	Md. Hasan	Rabeya	রাকিব	মো: হাছান	রাবেয়া	2000-01-01	\N	A+	Male	\N	01825977614	\N	নাওতলা	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	4	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01825977614	01825977614	rakib.skg@gmail.com	01825977614	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
340eb530-ab04-4c95-94bb-2d1394b8579a	\N	\N	2027-3-004	Tabassum	Omar Faruk	Sultana Akter	তাবাসুম	ওমর ফারুক	সুলতানা আক্তার	2000-01-01	\N	A+	Female	\N	01710000001	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	4	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01710000001	01710000001	tabassum2.skg@gmail.com	01710000001	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
170633f5-4f94-49f3-b8f5-61c89474cdd3	\N	\N	2027-P-005	Md. Minhaj	Md. Monir Hossain	Mosa. Sathi Akter	মো: মিনহাজ	মো: মনির হোসেন	মোসা: সাথী আক্তার	2000-01-01	\N	A+	Male	\N	01710000002	\N	নাওতলা	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	5	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01710000002	01710000002	minhaj.skg@gmail.com	01710000002	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
e62e7dad-96ed-4459-aa3b-0e79434aa05f	\N	\N	2027-4-003	Samiya Islam	Rafiqul Islam	Jesmin	সামিয়া ইসলাম	রফিকুল ইসলাম	জেছমিন	2000-01-01	\N	A+	Female	\N	01710000003	\N	নাওতলা	Madhaiya	Chandina	Cumilla	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	89a88239-7be2-4cf9-986d-e1804a600832	3	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01710000003	01710000003	samiya2.skg@gmail.com	01710000003	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
c543ddd3-667d-4fa4-930c-4abdba13f653	\N	\N	2027-N-007	Jahan Mahmud Ayan	Mamunur Rashid	Jesmin	জাহান মাহমুদ আয়ান	মামুনুর রশিদ	জেছমিন	2000-01-01	\N	A+	Male	\N	01630113848	\N	কুরপুকুরিয়া	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	7	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01630113848	01630113848	jahan.skg@gmail.com	01630113848	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
325b5799-f6d4-4624-a18f-824a9fbdfd91	\N	\N	2027-2-004	Mipping Roy Surjo	Rab Roy	Tumi Rani Pal	মিপ্পিং রায় সূর্য	রাব রায়	তুমি রানী পাল	2000-01-01	\N	A+	Male	\N	01762039137	\N	নাওতলা	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	4	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01762039137	01762039137	mipping.skg@gmail.com	01762039137	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
9f6ee9c5-4ea0-4de8-a4f3-e7550525a069	\N	\N	2027-4-004	Jahid Hasan	Sumon	Asma Akter	জাহিদ হাসান	সুমন	আছমা আক্তার	2000-01-01	\N	A+	Male	\N	01872560835	\N	মাধাইয়া	Madhaiya	Chandina	Cumilla	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	4	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01872560835	01872560835	jahid.skg@gmail.com	01872560835	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
8a76d3bb-0305-4df6-abab-d8370166cff3	\N	\N	2027-P-006	Jannat Akter	Sumon	Asma Akter	জান্নাত আক্তার	সুমন	আছমা আক্তার	2000-01-01	\N	A+	Female	\N	01872560835	\N	মাধাইয়া	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	baa38fc4-96dd-4346-a56a-2b5b5b79fab8	6	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01872560835	01872560835	jannat.skg@gmail.com	01872560835	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
2b8f71b3-5ffa-4665-bb67-e48ec1bac564	\N	\N	2027-P-007	Jobayer Ahmed	Sumon	Asma Akter	জোবায়ের আহমেদ	সুমন	আছমা আক্তার	2000-01-01	\N	A+	Male	\N	01872560835	\N	মাধাইয়া	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	7	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01872560835	01872560835	jobayer.skg@gmail.com	01872560835	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
069dc63a-e2e2-46d9-8af2-517a2175a25f	\N	\N	2027-P-008	Irfan Islam	Anwar Hossain	Adita	ইরফান ইসলাম	আনোয়ার হোসেন	আদিতা	2000-01-01	\N	A+	Male	\N	01869641626	\N	নাওতলা	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	8	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01869641626	01869641626	irfan.skg@gmail.com	01869641626	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
fefc35e7-a983-4eb5-ad33-d46514ef7405	\N	\N	2027-5-002	Jihab Uddin	Mostofa	Sahida	জিহাব উদ্দিন	মোস্তফা	সাহিদা	2000-01-01	\N	A+	Male	\N	01767770180	\N	মাধাইয়া	Madhaiya	Chandina	Cumilla	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	a04f562a-ecc0-4e2a-b748-1cd6ca40ca2a	2	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01767770180	01767770180	jihab.skg@gmail.com	01767770180	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
ba7da57f-2dd2-401f-952f-62947bfa62bb	\N	\N	2027-N-008	Soikot	Sanjoy	Champa	সৈকত	সঞ্জয়	চাম্পা	2000-01-01	\N	A+	Male	\N	01305931463	\N	মাধাইয়া	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	8	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01305931463	01305931463	soikot.skg@gmail.com	01305931463	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
fbdade8f-6cbe-4290-9e36-3d03c8169b99	\N	\N	2027-5-003	Abib	Abul Khayer	Shahnaj Akter	আবিব	আবুল খায়ের	শাহনাজ আক্তার	2000-01-01	\N	A+	Male	\N	01814887739	\N	মাধাইয়া	Madhaiya	Chandina	Cumilla	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	a04f562a-ecc0-4e2a-b748-1cd6ca40ca2a	3	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01814887739	01814887739	abib.skg@gmail.com	01814887739	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
88be06fc-940e-4265-b8d2-d98918890e75	\N	\N	2027-P-009	Tahfimul Is. Kaif	Kamal Hossain	Ajima Akter	তাহফিমুল ইস: কাইফ	কামাল হোসেন	আজিমা আক্তার	2000-01-01	\N	A+	Male	\N	01816922879	\N	নাওতলা	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	9	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01816922879	01816922879	tahfimul.skg@gmail.com	01816922879	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
9f1f29d9-4de3-49ad-9c70-855579c0b1b6	\N	\N	2027-K-003	Atoa Islam	Md. Saiful Is.	Salma Akter	আতোয়া ইসলাম	মো: সাইফুল ইস:	সালমা আক্তার	2000-01-01	\N	A+	Female	\N	01632318629	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	3	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01632318629	01632318629	atoa.skg@gmail.com	01632318629	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
1b959517-bf70-4c67-9186-4bfee53d1e11	\N	\N	2027-N-001	Abdullah Al Sami	Kamrul	Minu Akter	আব্দুল্লাহ আল সামী	কামরুল	মিনু আক্তার	2000-01-01	\N	A+	Male	\N	01741342346	\N	কাত্যায়ন	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	1	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01741342346	01741342346	abdullah.skg@gmail.com	01741342346	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
6215f5a2-8b9f-4dde-94f7-937e571cecb4	\N	\N	2027-N-002	Mosa. Tabassum Akter	Md. Al Tasim	Sadia Akter	মোসা: তাবাসুম আক্তার	মো: আল তাছিম	ছাদিয়া আক্তার	2000-01-01	\N	A+	Female	\N	01604834780	\N	কুচপুর	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	2	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01604834780	01604834780	tabassum.skg@gmail.com	01604834780	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
f0c0453a-aee1-483f-a663-00fda0301778	\N	\N	2027-N-003	Jannatul Mim	Mawla Mia	Nur Nahar	জান্নাতুল মিম	মাওলা মিয়া	নুর নাহার	2000-01-01	\N	A+	Female	\N	01891515126	\N	সাবের পুকুর পাড়	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	3	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01891515126	01891515126	jannatul.skg@gmail.com	01891515126	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
526da4dc-016f-4e50-ae71-cb3badef036c	\N	\N	2027-K-001	Fatema Tuj Johra	Shariful Islam	Mosa. Jobeda	ফাতেমা তুজ জোহরা	শরিফুল ইসলাম	মোসা: জোবেদা	2000-01-01	\N	A+	Female	\N	01401676101	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	1	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01401676101	01401676101	fatema.skg@gmail.com	01401676101	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
25d05494-479a-4b6d-a3e5-9611ca16801c	\N	\N	2027-2-001	Md. Rafi	Akter	Mosa. Kohinur Akter	মো: রাফি	আক্তার	মোসা: কহিনুর আক্তার	2000-01-01	\N	A+	Male	\N	01349710225	\N	মাধাইয়া	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	1	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01349710225	01349710225	rafi.skg@gmail.com	01349710225	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
27373886-f494-4476-a2cb-5e82e7845993	\N	\N	2027-3-001	Md. Abu Said	Md. Hossain	Mousumi Akter	মো: আবু সাইদ	মো: হোসেন	মৌসুমী আক্তার	2000-01-01	\N	A+	Male	\N	01974991161	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c973760b-38ed-49bb-b1a3-84407726ccaf	1	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01974991161	01974991161	abu.skg@gmail.com	01974991161	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
fa7a06d0-1314-4619-baa6-152be48e115a	\N	\N	2027-2-002	Mosa. Halima Tuj	Md. Hossain	Mousumi Akter	মোসা: হালিমা তুজ	মো: হোসেন	মৌসুমী আক্তার	2000-01-01	\N	A+	Female	\N	01974991161	\N	নাওতলা	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	2	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01974991161	01974991161	halima.skg@gmail.com	01974991161	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
ca5d794a-5ef2-49f1-abda-665beed75f05	\N	\N	2027-N-004	Soyaira Fatema	Nabi Alam	Suraiya	সোয়াইরা ফাতেমা	নবী আলম	সুরাইয়া	2000-01-01	\N	A+	Female	\N	01300992787	\N	আলীরটেক	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	4	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01300992787	01300992787	soyaira.skg@gmail.com	01300992787	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
535e4088-ce5c-40ae-92bc-edb6fd0860ba	\N	\N	2027-5-001	Abdullah Al Iyas	Imran	Habiba Akter	আব্দুল্লাহ আল ইয়াছ	ইমরান	হাবিবা আক্তার	2000-01-01	\N	A+	Male	\N	01824674031	\N	নাওতলা	Madhaiya	Chandina	Cumilla	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	a04f562a-ecc0-4e2a-b748-1cd6ca40ca2a	1	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01824674031	01824674031	abdullah2.skg@gmail.com	01824674031	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
46370f6e-6e22-4dd7-b5e3-96b7bc8aea56	\N	\N	2027-K-002	Md. Tamim Is.	Rabiullah	Taniya Akter	মো: তামিম ইস:	রবিউল্লাহ	তানিয়া আক্তার	2000-01-01	\N	A+	Male	\N	01627143518	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	2	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01627143518	01627143518	tamim.skg@gmail.com	01627143518	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
d74b7858-e0de-4adf-beba-bbf752c2f998	\N	\N	2027-4-001	Mariyam Islam	Rabiullah	Taniya Akter	মরিয়ম ইসলাম	রবিউল্লাহ	তানিয়া আক্তার	2000-01-01	\N	A+	Female	\N	01627143518	\N	নাওতলা	Madhaiya	Chandina	Cumilla	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	89a88239-7be2-4cf9-986d-e1804a600832	1	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01627143518	01627143518	mariyam.skg@gmail.com	01627143518	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
301f56d6-32ee-430e-a65d-2028bd9784ac	\N	\N	2027-1-001	Abida Islam	Saiful Islam	Ayesha	আবিদা ইসলাম	সাইফুল ইসলাম	আয়েশা	2000-01-01	\N	A+	Female	\N	01642780015	\N	নাওতলা	Madhaiya	Chandina	Cumilla	294102be-d5dd-430f-b4e5-8b38839f72f2	03f89d59-e3e7-4c28-a59e-6a6817d1f0ff	1	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01642780015	01642780015	abida.skg@gmail.com	01642780015	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
d995cc1f-2472-45d7-b53b-4ae9ae36b92c	\N	\N	2027-P-001	Abu Bakar Siddique	Saiful Islam	Ayesha	আবু বকর সিদ্দিক	সাইফুল ইসলাম	আয়েশা	2000-01-01	\N	A+	Male	\N	01642780015	\N	নাওতলা	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	1	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01642780015	01642780015	abu2.skg@gmail.com	01642780015	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
7b20b294-4416-4e10-b544-f11ee9f9f69f	\N	\N	2027-1-002	Maisha Nur	Mawla Molla	Ruma Akter	মাইশা নুর	মাওলা মোল্লা	রুমা আক্তার	2000-01-01	\N	A+	Female	\N	01895292266	\N	চৌহদ্দি	Madhaiya	Chandina	Cumilla	294102be-d5dd-430f-b4e5-8b38839f72f2	03f89d59-e3e7-4c28-a59e-6a6817d1f0ff	2	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01895292266	01895292266	maisha.skg@gmail.com	01895292266	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
ac135157-6a70-401f-9644-055f8cac62ab	\N	\N	2027-1-003	Ayman Labib	Aman Ullah	Lipi Moni	আয়মান লাবিব	আমান উল্লাহ	লিপি মনি	2000-01-01	\N	A+	Male	\N	01820051509	\N	নাওতলা	Madhaiya	Chandina	Cumilla	294102be-d5dd-430f-b4e5-8b38839f72f2	3ee50c5e-4fc4-420c-8069-1da056fdea32	3	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01820051509	01820051509	ayman.skg@gmail.com	01820051509	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
eb41c6a4-33f4-48cc-9b4d-e94bb8f2430c	\N	\N	2027-1-004	Abdullah Al Naim	Abu Said	Sabrin Akter	আব্দুল্লাহ আল নাঈম	আবু সাঈদ	সাবরিন আক্তার	2000-01-01	\N	A+	Male	\N	01716326156	\N	কাশিমপুর	Madhaiya	Chandina	Cumilla	294102be-d5dd-430f-b4e5-8b38839f72f2	3ee50c5e-4fc4-420c-8069-1da056fdea32	4	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01716326156	01716326156	abdullah3.skg@gmail.com	01716326156	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
c762ec73-6a93-4b5b-8c8b-6882e11f40a2	\N	\N	2027-N-005	Ayon Roy	Horipod Roy	Joyonti Rani	অয়ন রায়	হরিপদ রায়	জয়ন্তী রানী	2000-01-01	\N	A+	Male	\N	01862193291	\N	কাশিমপুর	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	5	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01862193291	01862193291	ayon.skg@gmail.com	01862193291	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
78edf60e-8177-46db-934b-1284f7549286	\N	\N	2027-4-002	Adiyat Hossain	Sohel Hossain	Farjana	আদিয়াত হোসাইন	সোহেল হোসেন	ফারজানা	2000-01-01	\N	A+	Male	\N	01747916039	\N	নাওতলা	Madhaiya	Chandina	Cumilla	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	2	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01747916039	01747916039	adiyat.skg@gmail.com	01747916039	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
9292ca02-70a7-46f0-a751-818a9ec11401	\N	\N	2027-P-002	Maisha Akter	Mahmud Alam	Sumi	মাইশা আক্তার	মাহমুদ আলম	সুমি	2000-01-01	\N	A+	Female	\N	01705736232	\N	নাওতলা	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	baa38fc4-96dd-4346-a56a-2b5b5b79fab8	2	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01705736232	01705736232	maisha2.skg@gmail.com	01705736232	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
63e49473-0a84-46e5-b049-f89b8c458e96	\N	\N	2027-5-004	Foysana Af. Kafin	Faruk Hossain	Shamima Akter	ফয়সানা আফ: কাফিন	ফারুক হোসেন	শামীমা আক্তার	2000-01-01	\N	A+	Female	\N	01915455009	\N	নাওতলা	Madhaiya	Chandina	Cumilla	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	8d865f01-ab2c-428f-bcf6-57b32dba0321	4	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01915455009	01915455009	foysana.skg@gmail.com	01915455009	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
1e921466-eefe-4859-94bc-977998ee6967	\N	\N	2027-K-004	Abiyan Ah. Rafi	Faruk Hossain	Shamima Akter	আবিয়ান আহ: রাফি	ফারুক হোসেন	শামীমা আক্তার	2000-01-01	\N	A+	Male	\N	01915455009	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	4	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01915455009	01915455009	abiyan.skg@gmail.com	01915455009	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
1d788056-4926-4512-9c4c-ba54678968ff	\N	\N	2027-1-005	Miftahul Jannat	Tahid Islam	Jannatul Ferdous	মিফতাহুল জান্নাত	তাহিদ ইসলাম	জান্নাতুল ফেরদৌস	2000-01-01	\N	A+	Female	\N	01604909184	\N	মাধাইয়া	Madhaiya	Chandina	Cumilla	294102be-d5dd-430f-b4e5-8b38839f72f2	03f89d59-e3e7-4c28-a59e-6a6817d1f0ff	5	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01604909184	01604909184	miftahul.skg@gmail.com	01604909184	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
056f6cfe-ed16-48d7-8493-6e1c6fc83314	\N	\N	2027-P-010	Mosa. Afiya Akter	Kawsar	Lipi Akter	মোসা: আফিয়া আক্তার	কাউছার	লিপি আক্তার	2000-01-01	\N	A+	Female	\N	01632206416	\N	নাওতলা	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	baa38fc4-96dd-4346-a56a-2b5b5b79fab8	10	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01632206416	01632206416	afiya.skg@gmail.com	01632206416	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
34879123-d77a-4e4a-97a7-a261abcd4297	\N	\N	2027-1-006	Saimul Is. Koayir	Saiful	Yasmin Akter	সাইমুল ইস: কোয়াইর	সাইফুল	ইয়াছমিন আক্তার	2000-01-01	\N	A+	Male	\N	01401609110	\N	কাশিমপুর	Madhaiya	Chandina	Cumilla	294102be-d5dd-430f-b4e5-8b38839f72f2	3ee50c5e-4fc4-420c-8069-1da056fdea32	6	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01401609110	01401609110	saimul.skg@gmail.com	01401609110	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
ca793605-dc79-4c91-afd8-bdb322629ebf	\N	\N	2027-K-005	Safwan Riyaj	Sharif	Rabiya Akter	সাফওয়ান রিয়াজ	শরিফ	রাবিয়া আক্তার	2000-01-01	\N	A+	Male	\N	01615623460	\N	কাশিমপুর	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	5	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01615623460	01615623460	safwan.skg@gmail.com	01615623460	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
f0974bc9-6dfa-4dd6-b026-5383ac51d692	\N	\N	2027-K-006	Abdul Al Rayan	Abdul Al Mamun	Umme Salma	আব্দুল আল রায়ান	আব্দুল আল মামুন	উম্মে সালমা	2000-01-01	\N	A+	Male	\N	01612273794	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	6	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01612273794	01612273794	abdul.skg@gmail.com	01612273794	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
d807d59b-24da-4ca8-8866-c20df30afd34	\N	\N	2027-K-007	Takiya Sultana Jobi	Jamal Hossain	Sahera	তাকিয়া সুলতানা জোবি	জামাল হোসেন	সাহেরা	2000-01-01	\N	A+	Female	\N	01870113148	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	7	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01870113148	01870113148	takiya.skg@gmail.com	01870113148	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
c25462fa-aa82-4183-bcd4-f3d485ea6105	\N	\N	2027-2-005	Syed Nohor Azad	Fahim Azad	Laki	সৈয়দ নহর আজাদ	ফাহিম আজাদ	লাকী	2000-01-01	\N	A+	Male	\N	01814392727	\N	নাওতলা	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	5	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01814392727	01814392727	syed.skg@gmail.com	01814392727	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
8a4ef170-3ca6-410e-bbab-6c9eb4110fc1	\N	\N	2027-N-009	Jannatul Mawa	Abul Hossain	Taslima Akter	জান্নাতুল মাওয়া	আবুল হোসেন	তাসলিমা আক্তার	2000-01-01	\N	A+	Female	\N	01770613498	\N	নাওতলা	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	9	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01770613498	01770613498	jannatul2.skg@gmail.com	01770613498	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
cf08c59c-bfd7-4196-a430-fd8ef6e9057e	\N	\N	2027-N-010	Abdullah Al Sami	Sumon	Mousumi	আব্দুল্লাহ আল সামী	সুমন	মৌসুমি	2000-01-01	\N	A+	Male	\N	01742700398	\N	নাওতলা	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	10	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01742700398	01742700398	abdullah5.skg@gmail.com	01742700398	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
149572f0-a1be-47c1-9555-a58f2949f936	\N	\N	2027-K-008	Abdi Al Hasib	Litton	Adita	আব্দি আল হাছিব	লিটন	আদিতা	2000-01-01	\N	A+	Male	\N	01889581724	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	8	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01889581724	01889581724	abdi.skg@gmail.com	01889581724	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
8a9d1313-12cc-4b29-8f00-49d6bae6eac9	\N	\N	2027-3-005	Imad Hossain	Jalal Hossain	Shilpi Akter	ইমাদ হোসেন	জালাল হোসেন	শিল্পি আ:	2000-01-01	\N	A+	Male	\N	00185039012	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c973760b-38ed-49bb-b1a3-84407726ccaf	5	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	00185039012	00185039012	imad.skg@gmail.com	00185039012	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
aead128a-b88c-4221-b5f9-cfef47ba0119	\N	\N	2027-P-011	Aditya Debnath	Sanjit Chandra Debnath	Bandana Debnath	আদিত্য দেবনাথ	সঞ্জিত চন্দ্র দেবনাথ	বন্দনা দেবনাথ	2000-01-01	\N	A+	Male	\N	01837267599	\N	বাশরাবাদ	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	11	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01837267599	01837267599	aditya.skg@gmail.com	01837267599	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
f6947544-b2ca-47a0-9fae-5eb09ea3615f	\N	\N	2027-K-009	Abrar Tahsin	Billal Hossain	Nurunahar	আবরার তাহসিন	বিল্লাল হোসেন	নুরুনাহার	2000-01-01	\N	A+	Male	\N	01948910974	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	9	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01948910974	01948910974	abrar.skg@gmail.com	01948910974	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
061d9c77-32d9-44b3-bb90-af0781a1d59e	\N	\N	2027-3-006	Afnan Jahan Mishi	Rabiullah	Aklima Akter	আফনান জাহান মিশি	রবিউল্লাহ	আকলিমা আ:	2000-01-01	\N	A+	Female	\N	01936749500	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	6	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01936749500	01936749500	afnan.skg@gmail.com	01936749500	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
1bf5b70c-73ba-42ea-829a-ab5e61dfdca7	\N	\N	2027-4-005	Khadija Islam Mortoza	Helayat Ho.	Nasrin	খাদিজা ইসলাম মরতজা	হেলায়াত হো:	নাছরিন	2000-01-01	\N	A+	Female	\N	01613846000	\N	নাওতলা	Madhaiya	Chandina	Cumilla	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	89a88239-7be2-4cf9-986d-e1804a600832	5	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01613846000	01613846000	khadija.skg@gmail.com	01613846000	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
e01556ff-1d87-41bf-9f37-70ba1e52ce67	\N	\N	2027-4-006	Lamiya Akter	Mannan	Mosa. Parvin	লামিয়া আক্তার	মান্নান	মোসা: পারভীন	2000-01-01	\N	A+	Female	\N	01842258824	\N	নাওতলা	Madhaiya	Chandina	Cumilla	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	89a88239-7be2-4cf9-986d-e1804a600832	6	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01842258824	01842258824	lamiya.skg@gmail.com	01842258824	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
662d62f6-d5d9-42f8-b5d9-c656cef4508a	\N	\N	2027-K-010	Ariyan Kabir	Humayun Kabir	Mosa. Sarmin	আরিয়ান কবির	হুমায়ুন কবির	মোসা: সারমিন	2000-01-01	\N	A+	Male	\N	01863105450	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	10	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01863105450	01863105450	ariyan.skg@gmail.com	01863105450	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
29e4d487-1276-419f-abf0-c138196a439d	\N	\N	2027-K-011	Abdullah Al Rafi	Imam Hossain	Fatema Akter	আব্দুল্লাহ আল রাফি	ইমাম হোসেন	ফাতেমা আক্তার	2000-01-01	\N	A+	Male	\N	01863105450	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	11	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01863105450	01863105450	abdullah6.skg@gmail.com	01863105450	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
79de39d7-4b3e-43d2-aadd-ac5a5dce948e	\N	\N	2027-N-011	Jobayer Ah. Araf	Imam Hossain	Fatema Akter	জুবায়ের আহ: আরাফ	ইমাম হোসেন	ফাতেমা আ:	2000-01-01	\N	A+	Male	\N	01863105450	\N	নাওতলা	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	11	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01863105450	01863105450	jobayer2.skg@gmail.com	01863105450	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
12eddf63-6ade-42b4-bfd4-d29b9aaf3e17	\N	\N	2027-1-007	Jannat Hossain	Anwar Ho.	Mahfuza Begum	জান্নাত হোসেন	আনোয়ার হো:	মাহফুজা বেগম	2000-01-01	\N	A+	Male	\N	01710000004	\N	নাওতলা	Madhaiya	Chandina	Cumilla	294102be-d5dd-430f-b4e5-8b38839f72f2	3ee50c5e-4fc4-420c-8069-1da056fdea32	7	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01710000004	01710000004	jannat2.skg@gmail.com	01710000004	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
f72bf37f-3cfc-449c-91db-2ab80b7e7079	\N	\N	2027-K-012	Jannatul Is. Jamiya	Azizul Is.	Sanjida Akter	জান্নাতুল ইস: জামিয়া	আজিজুল ইস:	সানজিদা আক্তার	2000-01-01	\N	A+	Female	\N	01948712837	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	12	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01948712837	01948712837	jannatul3.skg@gmail.com	01948712837	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
54cf7cd3-1b7a-4908-9ade-45bfd24a3c8d	\N	\N	2027-K-013	Abdur Rahman	Jakir	Tohmina Akter	আব্দুর রহমান	জাকির	তহমিনা আ:	2000-01-01	\N	A+	Male	\N	01814962099	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	13	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01814962099	01814962099	abdur.skg@gmail.com	01814962099	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
645c35c5-3549-418c-9c27-13a7e4b57567	\N	\N	2027-5-005	Sadjida Akter	Rafiqul Is.	Taniya Akter	সাদজিদা আক্তার	রফিকুল ইস:	তানিয়া আ:	2000-01-01	\N	A+	Female	\N	01733782010	\N	আলীরটেক	Madhaiya	Chandina	Cumilla	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	8d865f01-ab2c-428f-bcf6-57b32dba0321	5	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01733782010	01733782010	sadjida.skg@gmail.com	01733782010	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
8848c571-89a5-423e-9b9e-3c0bddd55fa7	\N	\N	2027-P-012	Md. Fayjul Karim Sagor	Md. Humayun	Fatema Akter	মো: ফয়জুল করিম সাগর	মো: হুমায়ুন	ফাতেমা আক্তার	2000-01-01	\N	A+	Male	\N	01890517911	\N	নাওতলা	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	12	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01890517911	01890517911	fayjul.skg@gmail.com	01890517911	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
dacc7fbc-65d4-4eb7-84b5-0a4dd6db4de0	\N	\N	2027-K-014	Saif Islam	Saidul	Roksan	সাইফ ইসলাম	সাইদুল	রোকসান	2000-01-01	\N	A+	Male	\N	01835725946	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	14	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01835725946	01835725946	saif.skg@gmail.com	01835725946	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
7d1a5107-5661-491b-9505-9847c25e2805	\N	\N	2027-P-013	Tripti Debnath	Titon Debnath	Purnima Rani Debnath	তৃপ্তী দেবনাথ	টিটন দেবনাথ	পূর্ণিমা রানী দেবনাথ	2000-01-01	\N	A+	Female	\N	01724835179	\N	বাশরাবাদ	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	baa38fc4-96dd-4346-a56a-2b5b5b79fab8	13	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01724835179	01724835179	tripti.skg@gmail.com	01724835179	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
5d0b7b7c-553e-4da6-88bc-9833ba2f43b5	\N	\N	2027-K-015	Naima Isa Tohfa	Shahjahan	Fahima Akter	নাঈমা ইসা তোহফা	শাহজাহান	ফাহিমা আক্তার	2000-01-01	\N	A+	Female	\N	01997259337	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	15	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01997259337	01997259337	naima.skg@gmail.com	01997259337	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
63f01757-2093-4e89-8e09-eff522ac1d92	\N	\N	2027-P-014	Md. Abdullah	Kabir Hossain	Mina Akter	মো: আব্দুল্লাহ	কবির হোসেন	মীনা আক্তার	2000-01-01	\N	A+	Male	\N	01746502011	\N	নাওতলা	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	14	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01746502011	01746502011	abdullah7.skg@gmail.com	01746502011	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
06064d29-fb08-4f17-9c07-5408aaaabfdd	\N	\N	2027-N-012	Ayesha Siddika	Kabir Hossain	Mina Akter	আয়শা সিদ্দিকা	কবির হোসেন	মীনা আক্তার	2000-01-01	\N	A+	Female	\N	01746502011	\N	নাওতলা	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	12	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01746502011	01746502011	ayesha.skg@gmail.com	01746502011	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
e8a4a84a-3016-4d1b-a0c2-190eeb958b95	\N	\N	2027-N-013	Raitul Is. Arif	Arif Sarkar	Rojina Akter	রাইতুল ইস: আরিফ	আরিফ সরকার	রোজিনা আক্তার	2000-01-01	\N	A+	Male	\N	01318886628	\N	কাশিমপুর	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	13	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01318886628	01318886628	raitul.skg@gmail.com	01318886628	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
bca2b3aa-9d18-4c76-b047-2ce6feb7a160	\N	\N	2027-K-016	Israt Jahan Fahima	Foysal Ahmed	Adiba Begum	ইসরাত জাহান ফাহিমা	ফয়সাল আহমেদ	আদিবা বেগম	2000-01-01	\N	A+	Female	\N	01860622376	\N	মাধাইয়া	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	16	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01860622376	01860622376	israt.skg@gmail.com	01860622376	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
681d4256-73af-4c9a-a661-e5348180fb65	\N	\N	2027-3-007	Mariyam Akter	Ariful Islam	Ayesha Akter	মারিয়াম আক্তার	আরিফুল ইসলাম	আয়েশা আক্তার	2000-01-01	\N	A+	Female	\N	01829399889	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	7	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01829399889	01829399889	mariyam2.skg@gmail.com	01829399889	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
57e9a849-fc57-42b7-872d-942010fca04d	\N	\N	2027-5-006	Ingar A. Sayra	Ibrahim	Shamima Akter	ইনগার আ: ছায়রা	ইব্রাহিম	শামীমা আ:	2000-01-01	\N	A+	Female	\N	01837085998	\N	নাওতলা	Madhaiya	Chandina	Cumilla	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	8d865f01-ab2c-428f-bcf6-57b32dba0321	6	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01837085998	01837085998	ingar.skg@gmail.com	01837085998	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
eb6a1fa3-bf2e-4e47-b626-9b3a89654d8b	\N	\N	2027-K-017	A. Rahman Al Mamun	Mohiuddin	Mosa. Laki	আ: রহমান আল মামুন	মহিউদ্দিন	মোসা: লাকী	2000-01-01	\N	A+	Male	\N	01710000005	\N	কাশিমপুর	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	17	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01710000005	01710000005	a.skg@gmail.com	01710000005	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
001c5200-32fb-448c-a9f4-66b269f53856	\N	\N	2027-3-008	Tanha Akter Rafiya	Kuddus	Tanha Akter	তানহা আক্তার রাফিয়া	কুদ্দুস	তানহা আক্তার	2000-01-01	\N	A+	Female	\N	01755000415	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	8	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01755000415	01755000415	tanha.skg@gmail.com	01755000415	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
fbfd85d4-fcd9-41ac-aa6b-bf63459b915f	\N	\N	2027-K-018	Takiya Sultana	Jakir	Lipi Akter	তাকিয়া সুলতানা	জাকির	লিপি আ:	2000-01-01	\N	A+	Female	\N	01755000415	\N	মাধাইয়া	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	18	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01755000415	01755000415	takiya2.skg@gmail.com	01755000415	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
6e359539-ec15-4dd2-8423-ddbf696dd13c	\N	\N	2027-N-014	Adiba Tasnim	Amir Hossain	Najmin Akter	আদিবা তাসনিম	আমির হোসেন	নাজমিন আক্তার	2000-01-01	\N	A+	Female	\N	01311123254	\N	নাওতলা	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	14	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01311123254	01311123254	adiba.skg@gmail.com	01311123254	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
601176f8-8406-4bda-aae2-6490fc166d25	\N	\N	2027-K-019	Samiya Akter	Shahjahan	Fahima Akter	সামিয়া আক্তার	শাহজাহান	ফাহিমা আ:	2000-01-01	\N	A+	Female	\N	01764083600	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	19	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01764083600	01764083600	samiya3.skg@gmail.com	01764083600	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
1fd46a2b-cdb8-4091-b4a6-d8d2eea8af21	\N	\N	2027-P-015	Ahnaf Mahmud	Rashed	Asma Akter	আহনাফ মাহমুদ	রাশেদ	আসমা আক্তার	2000-01-01	\N	A+	Male	\N	01676747171	\N	নাওতলা	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	15	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01676747171	01676747171	ahnaf.skg@gmail.com	01676747171	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
e62bcfe1-02be-49ca-8302-df179fb2ad81	\N	\N	2027-N-015	Sabiha Is. Laya	Shahidul Islam	Rehana Akter	সাবিহা ইস: লায়া	শহীদুল ইসলাম	রেহানা আক্তার	2000-01-01	\N	A+	Female	\N	01316362124	\N	কাশিমপুর	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	15	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01316362124	01316362124	sabiha.skg@gmail.com	01316362124	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
aec61267-d327-4d29-86b4-be50287c375a	\N	\N	2027-K-020	Maisha Akter	Sumon	Shahinur Akter	মাইশা আক্তার	সুমন	শাহিনুর আক্তার	2000-01-01	\N	A+	Female	\N	01347112521	\N	কাশিমপুর	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	20	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01347112521	01347112521	maisha3.skg@gmail.com	01347112521	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
1e69b285-ddf7-4d63-99f9-1b243e664649	\N	\N	2027-N-016	Taba Islam Jeri	Rabiullah	Sharmin Akter	তাবা ইসলাম জেরি	রবিউল্লাহ	শারমিন আক্তার	2000-01-01	\N	A+	Female	\N	01633047168	\N	কাশিমপুর	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	16	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01633047168	01633047168	taba.skg@gmail.com	01633047168	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
7519cb38-4f52-49e2-9918-55ad1c97517a	\N	\N	2027-K-021	Mushihaz	Sahidul Mohsin	Mosa. Mousumi	মুশিহাজ	সহিদুল মহসিন	মোসা: মৌসুমী	2000-01-01	\N	A+	Male	\N	01703635100	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	21	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01703635100	01703635100	mushihaz.skg@gmail.com	01703635100	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
f747db3f-e2e7-4f2e-b439-6639e875d87b	\N	\N	2027-3-009	Umme Habiba	Mojibur Rahman	Kabina Akter	উম্মে হাবিবা	মজিবুর রহমান	কাবিনা আক্তার	2000-01-01	\N	A+	Female	\N	01852325543	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	9	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01852325543	01852325543	umme.skg@gmail.com	01852325543	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
0b52a49b-e1c0-4c85-a38e-69235e583855	\N	\N	2027-4-007	Adiba	Azizur Rahman	Kabina Akter	আদিবা	আজিজুর রহমান	কাবিনা আ:	2000-01-01	\N	A+	Female	\N	01852325543	\N	নাওতলা	Madhaiya	Chandina	Cumilla	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	89a88239-7be2-4cf9-986d-e1804a600832	7	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01852325543	01852325543	adiba2.skg@gmail.com	01852325543	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
a2b79ca1-8ea8-4b8f-972f-95077345895e	\N	\N	2027-N-017	Md. Yusuf Ahmed	Shahidullah	Fahima Akter	মো: ইউসুফ আহমেদ	শহীদুল্লাহ	ফাহিমা আক্তার	2000-01-01	\N	A+	Male	\N	01407508507	\N	নাওতলা	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	17	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01407508507	01407508507	yusuf.skg@gmail.com	01407508507	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
9d648d7a-6ed4-4655-8d5e-21bd29c8f82b	\N	\N	2027-4-008	Md. Nihan	Mohammad Abul Bashar	Hajera	মো: নিহান	মোহাম্মদ আবুল বাশার	হাজেরা	2000-01-01	\N	A+	Male	\N	01877273014	\N	নাওতলা	Madhaiya	Chandina	Cumilla	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	8	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01877273014	01877273014	nihan.skg@gmail.com	01877273014	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
59548241-17a9-4437-8cd7-030924477009	\N	\N	2027-N-018	Mahisha Akter	Md. Nadim Hossain	Mahmuda Akter	মাহিশা আক্তার	মো: নাদিম হোসেন	মাহমুদা আক্তার	2000-01-01	\N	A+	Female	\N	01796291695	\N	নাওতলা	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	18	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01796291695	01796291695	mahisha.skg@gmail.com	01796291695	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
39630ea5-5f6b-4dc3-859e-ab169fcad850	\N	\N	2027-5-007	Hussain Hossain	Md. Jasim Uddin	Ruby Akter	হুসাইন হোসাইন	মো: জসিম উদ্দিন	রুবি আক্তার	2000-01-01	\N	A+	Male	\N	01882368691	\N	নাওতলা	Madhaiya	Chandina	Cumilla	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	a04f562a-ecc0-4e2a-b748-1cd6ca40ca2a	7	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01882368691	01882368691	hussain.skg@gmail.com	01882368691	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
b3f96438-cd3f-4849-9976-84a0ac0ab8fe	\N	\N	2027-N-019	Adnar Mahmud	Foysal Ahmed	Fatema Akter	আদনার মাহমুদ	ফয়সাল আহমেদ	ফাতেমা আক্তার	2000-01-01	\N	A+	Male	\N	01606956436	\N	নাওতলা	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	19	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01606956436	01606956436	adnar.skg@gmail.com	01606956436	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
47f33301-f1c7-4b75-891d-3f8c696b1cbf	\N	\N	2027-4-009	Rahad Kazi Nur	Md. Nabi Alam	Ahma Akter	রাহাদ কাজী নূর	মো: নবী আলম	আহমা আক্তার	2000-01-01	\N	A+	Male	\N	01824794607	\N	নাওতলা	Madhaiya	Chandina	Cumilla	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	9	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01824794607	01824794607	rahad.skg@gmail.com	01824794607	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
ca8e163c-7966-42e4-b27b-735213d98b6d	\N	\N	2027-1-008	Arafat	Md. Nabi Alma	Asma Akter	আরাফাত	মো: নবী আলমা	আছমা আক্তার	2000-01-01	\N	A+	Male	\N	01824794607	\N	নাওতলা	Madhaiya	Chandina	Cumilla	294102be-d5dd-430f-b4e5-8b38839f72f2	3ee50c5e-4fc4-420c-8069-1da056fdea32	8	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01824794607	01824794607	arafat.skg@gmail.com	01824794607	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
84dfec39-8e48-4eda-b19b-626cccf31cd3	\N	\N	2027-K-022	Fateha Is. Fiha	Md. Farhad	Farjana Akter	ফাতেহা ইস: ফিহা	মো: ফরহাদ	ফারজানা আক্তার	2000-01-01	\N	A+	Female	\N	01308434125	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	22	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01308434125	01308434125	fateha.skg@gmail.com	01308434125	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
75310822-632a-4de2-954b-d60a959ff2da	\N	\N	2027-2-006	Afra Ibnat Farin	Faruk	Ayesha Akter	আফরা ইবনাত ফারিন	ফারুক	আয়েশা আক্তার	2000-01-01	\N	A+	Female	\N	01770005558	\N	নাওতলা	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	6	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01770005558	01770005558	afra.skg@gmail.com	01770005558	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
9c365732-3fbc-4159-9918-a4ee1e205c82	\N	\N	2027-K-023	Samiya Akter	Sohel Rana	Mosa. Afsana Akter	সামিয়া আক্তার	সোহেল রানা	মোসা: আফসানা আক্তার	2000-01-01	\N	A+	Female	\N	01763516820	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	23	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01763516820	01763516820	samiya4.skg@gmail.com	01763516820	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
5c209bee-005b-4b8c-9ba1-e6d8d6d18f5e	\N	\N	2027-2-007	Abdullah Abrar Ya	Md. Sirajul Islam	Supriya Biswas	আব্দুল্লাহ আবরার ইয়া	মো: সিরাজুল ইসলাম	সুপ্রিয়া বিশ্বাস	2000-01-01	\N	A+	Male	\N	01869143282	\N	কালীরহাট	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	7	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01869143282	01869143282	abdullah8.skg@gmail.com	01869143282	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
d94d254d-6982-4725-8683-f497113c483b	\N	\N	2027-P-016	Sahitya Biswas	Subrata Kumar Biswas	Momtaz Begum Tui	সাহিত্য বিশ্বাস	সুব্রত কুমার বিশ্বাস	মমতাজ বেগম তুই	2000-01-01	\N	A+	Male	\N	01773542580	\N	নাওতলা	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	16	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01773542580	01773542580	sahitya.skg@gmail.com	01773542580	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
cb54ca1b-4342-4105-a646-cb9129df7024	\N	\N	2027-1-009	Farhan Sawdagar	Foyez Ahmed	Sharrin Akter	ফারহান সওদাগর	ফয়েজ আহমেদ	শাররিন আ:	2000-01-01	\N	A+	Male	\N	01854082980	\N	নাওতলা	Madhaiya	Chandina	Cumilla	294102be-d5dd-430f-b4e5-8b38839f72f2	3ee50c5e-4fc4-420c-8069-1da056fdea32	9	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01854082980	01854082980	farhan.skg@gmail.com	01854082980	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
4c894a90-d57b-4264-b1c1-d90ff826b476	\N	\N	2027-4-010	Arafat Hossain	Alamgir Hossain	Sharrin Akter	আরাফাত হোসেন	আলমগীর হোসেন	শাররিন আ:	2000-01-01	\N	A+	Male	\N	01854082980	\N	নাওতলা	Madhaiya	Chandina	Cumilla	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	10	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01854082980	01854082980	arafat2.skg@gmail.com	01854082980	\N	active	2026-12-23 09:12:22.652719+00	2026-12-23 09:12:22.652719+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
65c40e52-d6c7-4f2a-b7c3-e39bafe0aa9c	\N	\N	2027-4-011	Amir Hamza	Delowar	Mariyam Akter	আমির হামজা	দেলোয়ার	মরিয়ম আক্তার	2000-01-01	\N	A+	Male	\N	01322963152	\N	নাওতলা	Madhaiya	Chandina	Cumilla	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	11	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01322963152	01322963152	amir.skg@gmail.com	01322963152	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
77051509-8361-42d8-bdb0-20b4dbdf5055	\N	\N	2027-1-010	Abu Bakar	Shahin	Mosa. Asma	আবু বকর	শাহীন	মোসা: আছমা	2000-01-01	\N	A+	Male	\N	01815233910	\N	নাওতলা	Madhaiya	Chandina	Cumilla	294102be-d5dd-430f-b4e5-8b38839f72f2	3ee50c5e-4fc4-420c-8069-1da056fdea32	10	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01815233910	01815233910	abu3.skg@gmail.com	01815233910	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
99e799b4-15d7-4aa9-b63a-093e373f0770	\N	\N	2027-2-008	Abdullah Hossain	Kashem	Farida Akter	আব্দুল্লাহ হোসেন	কাশেম	ফরিদা আক্তার	2000-01-01	\N	A+	Male	\N	01604909351	\N	নাওতলা	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	8	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01604909351	01604909351	abdullah9.skg@gmail.com	01604909351	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
8a336579-22a3-40d7-9296-64c49537e92d	\N	\N	2027-3-010	Nabila Sultana Sabiya	Md. Mumin	Farjana Akter	নাবিলা সুলতানা সাবিয়া	মো: মুমিন	ফারজানা আক্তার	2000-01-01	\N	A+	Female	\N	01985172827	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	10	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01985172827	01985172827	nabila.skg@gmail.com	01985172827	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
e82e9d86-a0e0-4810-a04d-04fad2acab0b	\N	\N	2027-2-009	Sayma Akter	Shahaj Uddin	Nilufa	সায়মা আক্তার	শাহাজ উদ্দিন	নিলুফা	2000-01-01	\N	A+	Female	\N	01710000010	\N	নাওতলা	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	9	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01710000010	01710000010	sayma.skg@gmail.com	01710000010	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
afa747f9-292b-4856-80c0-38d3df300c57	\N	\N	2027-K-024	Tohfa Is. Afra	Ibrahim Khalil	Salma	তোহফা ইস: আফরা	ইব্রাহিম খলিল	সালমা	2000-01-01	\N	A+	Female	\N	01825916983	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	24	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01825916983	01825916983	tohfa.skg@gmail.com	01825916983	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
68be05b0-26b9-413d-9e2d-4b28f9845980	\N	\N	2027-5-008	Afnan Jahan Mariyam	Ibrahim Khalil	Salma	আফনান জাহান মারিয়াম	ইব্রাহিম খলিল	সালমা	2000-01-01	\N	A+	Female	\N	01825916983	\N	নাওতলা	Madhaiya	Chandina	Cumilla	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	8d865f01-ab2c-428f-bcf6-57b32dba0321	8	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01825916983	01825916983	afnan2.skg@gmail.com	01825916983	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
d2ae4bfb-511e-4bd9-8234-47c1e8a152ba	\N	\N	2027-2-010	Hazrat Ali	Abul Kalam	Ferdousi	হযরত আলী	আবুল কালাম	ফেরদৌসী	2000-01-01	\N	A+	Male	\N	01980197850	\N	নাওতলা	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	10	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01980197850	01980197850	hazrat.skg@gmail.com	01980197850	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
6c7f35df-eba6-4419-822b-2a78b97e6288	\N	\N	2027-4-012	Nafisa Akter	Md. Nasir Uddin	Shamsun Nahar	নাফিসা আক্তার	মো: নাছির উদ্দিন	শামসুন নাহার	2000-01-01	\N	A+	Female	\N	01621648893	\N	নাওতলা	Madhaiya	Chandina	Cumilla	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	89a88239-7be2-4cf9-986d-e1804a600832	12	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01621648893	01621648893	nafisa.skg@gmail.com	01621648893	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
93997053-d0b6-4aa9-9ff1-64d681780264	\N	\N	2027-K-025	Mushfika Alam Mim	Morshed Alam	Kakuli Akter	মুশফিকা আলম মিম	মোর্শেদ আলম	কাকুলি আক্তার	2000-01-01	\N	A+	Female	\N	01862193606	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	25	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01862193606	01862193606	mushfika.skg@gmail.com	01862193606	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
b18823c7-ec63-471d-86b8-ab9ca64e7907	\N	\N	2027-P-017	Abdul Kader	Mujahid Ali	Tahmina Akter	আব্দুল কাদের	মোজাহিদ আলী	তাহমিনা আক্তার	2000-01-01	\N	A+	Male	\N	01622016794	\N	নাওতলা	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	17	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01622016794	01622016794	abdul2.skg@gmail.com	01622016794	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
975212a7-c07f-4293-a8af-31f77833b9d4	\N	\N	2027-2-011	Muntahin Raiyan	Mehedi Hasan Jakir	Sadia Akter	মুনতাহিন রাইয়ান	মেহেদী হাসান জাকির	সাদিয়া আক্তার	2000-01-01	\N	A+	Male	\N	01957067146	\N	নাওতলা	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	11	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01957067146	01957067146	muntahin.skg@gmail.com	01957067146	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
9e0853e6-2500-46aa-8759-9a39f35c3ffe	\N	\N	2027-K-026	Mosa. Toya	Md. Aman Ullah	Sanjida A. Shipa	মোসা: তোয়া	মো: আমান উল্লাহ	সানজিদা আ: শিপা	2000-01-01	\N	A+	Female	\N	01931572434	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	26	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01931572434	01931572434	toya.skg@gmail.com	01931572434	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
4a63366d-2286-4487-a248-5fa928be2081	\N	\N	2027-P-018	Abir Islam	Md. Aman Ullah	Sanjida A. Shipa	আবির ইসলাম	মো: আমান উল্লাহ	সানজিদা আ: শিপা	2000-01-01	\N	A+	Male	\N	01931572434	\N	নাওতলা	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	18	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01931572434	01931572434	abir.skg@gmail.com	01931572434	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
a64aaccd-7562-43e4-9764-90b5520e41d2	\N	\N	2027-3-011	Arisha Afrin Toya	Abul Bashar	Sharmin Akter	আরিশা আফরিন তোয়া	আবুল বাশার	শারমিন আ:	2000-01-01	\N	A+	Female	\N	01864342804	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	11	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01864342804	01864342804	arisha.skg@gmail.com	01864342804	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
fc28ef3f-72b4-421a-b611-e801970c4bcf	\N	\N	2027-5-009	Alifa Is. Bushra	Abul Bashar	Sharmin Akter	আলিফা ইস: বুশরা	আবুল বাশার	শারমিন আক্তার	2000-01-01	\N	A+	Female	\N	01864342804	\N	নাওতলা	Madhaiya	Chandina	Cumilla	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	8d865f01-ab2c-428f-bcf6-57b32dba0321	9	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01864342804	01864342804	alifa.skg@gmail.com	01864342804	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
ca489b61-c18d-4425-a781-0e17d5067c4c	\N	\N	2027-3-012	Arjuda Sultana Jeli	Md. Mamun	Mosa. Liza Akter	আরজুদা সুলতানা জেলি	মো: মামুন	মোসা: লিজা আ:	2000-01-01	\N	A+	Female	\N	01622135173	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	12	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01622135173	01622135173	arjuda.skg@gmail.com	01622135173	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
3c3fd423-2556-47a6-b41c-ba8056efee78	\N	\N	2027-N-020	Md. Ifran	Yusuf	Mosa. Ruby Akter	মো: ইফরান	ইউসুফ	মোসা: রুবি আ:	2000-01-01	\N	A+	Male	\N	01840529511	\N	নাওতলা	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	20	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01840529511	01840529511	ifran.skg@gmail.com	01840529511	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
1ae4b06a-f01d-447e-8519-d9aa056a81b2	\N	\N	2027-2-012	Salman Sarkar	Sohel Sarkar	Shilpi Akter	সালমান সরকার	সোহেল সরকার	শিল্পী আক্তার	2000-01-01	\N	A+	Male	\N	01985172700	\N	নাওতলা	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	12	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01985172700	01985172700	salman.skg@gmail.com	01985172700	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
9d988e3c-a236-403f-9e87-3fb348eb218a	\N	\N	2027-N-021	Md. Afif Hossain	Afif	Hossain	মো: আফিফ হোসাইন	আফিফ	হোসাইন	2000-01-01	\N	A+	Male	\N	01867544760	\N	নাওতলা	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	21	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01867544760	01867544760	afif.skg@gmail.com	01867544760	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
cd886d2d-87ec-4bc1-b37b-dd84fc0ff7d2	\N	\N	2027-3-013	Nurunahar	Abul Hossain	Shamsunnahar	নুরুনাহার	আবুল হোসেন	শামসুন্নাহার	2000-01-01	\N	A+	Female	\N	01836280866	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	13	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01836280866	01836280866	nurunahar.skg@gmail.com	01836280866	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
d9b13052-e733-4194-b2a1-10b2751cd786	\N	\N	2027-N-022	Ibrahim	Abul Hossain	Shamsunnahar	ইব্রাহিম	আবুল হোসেন	শামসুন্নাহার	2000-01-01	\N	A+	Male	\N	01836280866	\N	নাওতলা	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	22	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01836280866	01836280866	ibrahim.skg@gmail.com	01836280866	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
6cb14122-449d-47f1-a2d2-42b6be8201e0	\N	\N	2027-N-023	Mariyam	Abul Hossain	Shamsunnahar	মরিয়ম	আবুল হোসেন	শামসুন্নাহার	2000-01-01	\N	A+	Female	\N	01836280866	\N	নাওতলা	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	23	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01836280866	01836280866	mariyam3.skg@gmail.com	01836280866	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
beacfa15-b397-4ab9-bdf3-f2d50cf75ee9	\N	\N	2027-2-013	Adiba Islam	Tajul Islam	Sunaiya Akter	আদিবা ইসলাম	তাজুল ইসলাম	ছুনাইয়া আক্তার	2000-01-01	\N	A+	Female	\N	01607552091	\N	নাওতলা	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	13	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01607552091	01607552091	adiba3.skg@gmail.com	01607552091	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
57ad56ad-daa7-4dc4-b54e-f991b264b1a0	\N	\N	2027-5-010	Meher Abrin	Rezaul Karim	Mahmuda	মেহের আবরিন	রেজাউল করিম	মাহমুদা	2000-01-01	\N	A+	Female	\N	01639704674	\N	নাওতলা	Madhaiya	Chandina	Cumilla	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	8d865f01-ab2c-428f-bcf6-57b32dba0321	10	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01639704674	01639704674	meher.skg@gmail.com	01639704674	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
de07f71e-e278-4aed-91b9-ecc41e6ab5e5	\N	\N	2027-2-014	Mohana Sarkar	Sumon Mia	Sumi Akter	মোহানা সরকার	সুমন মিয়া	সুমি আক্তার	2000-01-01	\N	A+	Female	\N	01613823714	\N	নাওতলা	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	14	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01613823714	01613823714	mohana.skg@gmail.com	01613823714	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
018ced94-d65f-4e13-8c79-fbbf1d3e8fb7	\N	\N	2027-P-019	Md. Osman Goni	Md. Billal	Tahmina Akter	মো: ওসমান গনি	মো: বিল্লাল	তাহমিনা আ:	2000-01-01	\N	A+	Male	\N	01622135110	\N	নাওতলা	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	19	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01622135110	01622135110	osman.skg@gmail.com	01622135110	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
dfcb3a22-6eca-457e-92b2-458410a44230	\N	\N	2027-3-014	Nafisa Jahan	Nasir	Nasrin Akter	নাফিসা জাহান	নাছির	নাছরিন আ:	2000-01-01	\N	A+	Female	\N	01827297102	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	14	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01827297102	01827297102	nafisa2.skg@gmail.com	01827297102	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
6bc4f59f-4229-40d3-ab70-38eb6bca2c66	\N	\N	2027-3-015	Md. Ahad	Abul Hossain	Mosa. Sahana Akter	মো: আহাদ	আবুল হোসেন	মোসা: সাহানা আ:	2000-01-01	\N	A+	Male	\N	01854896311	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c973760b-38ed-49bb-b1a3-84407726ccaf	15	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01854896311	01854896311	ahad.skg@gmail.com	01854896311	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
b4d9ae71-bc06-4266-9ab0-bb65a1726828	\N	\N	2027-4-013	Jobayer Abdullah	Kamal	Shilpi Akter	জোবায়ের আব্দুল্লাহ	কামাল	শিল্পী আ:	2000-01-01	\N	A+	Male	\N	01310734793	\N	নাওতলা	Madhaiya	Chandina	Cumilla	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	13	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01310734793	01310734793	jobayer3.skg@gmail.com	01310734793	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
a4cb6341-f13a-41be-9967-f459f7e2512b	\N	\N	2027-3-016	Saifa Is. Binte Adam	Adam	Shamima Akter	সাইফা ইস: বিনতে আদম	আদম	শামীমা আ:	2000-01-01	\N	A+	Female	\N	01647171194	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	16	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01647171194	01647171194	saifa.skg@gmail.com	01647171194	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
f5a4a8e3-4ed2-462a-aee2-5e54daaa7d2b	\N	\N	2027-2-015	Ayman	Billal Hossain	Jhorna	আয়মান	বিল্লাল হোসেন	ঝর্ণা	2000-01-01	\N	A+	Male	\N	01710000011	\N	নাওতলা	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	15	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01710000011	01710000011	ayman2.skg@gmail.com	01710000011	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
c8a7cf3a-e29e-4afc-b2d0-ecd450f86724	\N	\N	2027-K-027	Rahma Akter	Safi Ullah	Rupali Akter	রাহমা আক্তার	ছফি উল্লাহ	রুপালি আ:	2000-01-01	\N	A+	Female	\N	01870573495	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	27	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01870573495	01870573495	rahma2.skg@gmail.com	01870573495	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
d20729b8-00b2-4aa6-ab7b-5dbba8fa1904	\N	\N	2027-3-017	Fahad Hossain	Abu Salam	Shahina Begum	ফাহাদ হোসেন	আবু সালাম	শাহিনা বেগম	2000-01-01	\N	A+	Male	\N	01881776070	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c973760b-38ed-49bb-b1a3-84407726ccaf	17	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01881776070	01881776070	fahad.skg@gmail.com	01881776070	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
58d03702-a31f-4b42-a4e1-96a84f3afd52	\N	\N	2027-1-011	Tahmid Ah. Omar	Kamrul	Mosa	তাহমিদ আহ: ওমর	কামরুল	মোসা	2000-01-01	\N	A+	Male	\N	01747053907	\N	নাওতলা	Madhaiya	Chandina	Cumilla	294102be-d5dd-430f-b4e5-8b38839f72f2	3ee50c5e-4fc4-420c-8069-1da056fdea32	11	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01747053907	01747053907	tahmid.skg@gmail.com	01747053907	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
b5a60d18-304a-41f4-88f8-67327e58cdaa	\N	\N	2027-N-024	Meher Is. Nata	Shahjahan	Hafsa Akter	মেহের ইস: নাতা	শাহজাহান	হাফসা আ:	2000-01-01	\N	A+	Female	\N	01724863858	\N	নাওতলা	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	24	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01724863858	01724863858	meher2.skg@gmail.com	01724863858	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
d013fc7f-46ac-4eb2-8666-6b96865212e9	\N	\N	2027-4-014	Md. Fahim	Md. Alam	Fatema	মো: ফাহিম	মো: আলম	ফাতেমা	2000-01-01	\N	A+	Male	\N	01720883806	\N	ধানরী	Madhaiya	Chandina	Cumilla	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	14	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01720883806	01720883806	fahim.skg@gmail.com	01720883806	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
3461d082-0549-44d5-887e-13815c54993c	\N	\N	2027-2-016	Puja Rani	Sanjoy Roy	Suborna Shil	পূজা রানী	সঞ্জয় রায়	সূবর্ণা শীল	2000-01-01	\N	A+	Female	\N	01781957359	\N	নাওতলা	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	16	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01781957359	01781957359	puja.skg@gmail.com	01781957359	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
4d7c6fc6-41d4-4b6e-ba1c-9303d1bdcb4f	\N	\N	2027-4-015	Rafsan	Tanju Sarkar	Rabiya Akter	রাফসান	তাঞ্জু সরকার	রাবিয়া আ:	2000-01-01	\N	A+	Male	\N	01710000012	\N	সোনাপুর	Madhaiya	Chandina	Cumilla	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	15	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01710000012	01710000012	rafsan.skg@gmail.com	01710000012	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
3c97ffe8-823e-4cc5-ad71-e978bbb4b2ac	\N	\N	2027-N-025	Tamanna	Tanju Sarkar	Rabiya Akter	তামান্না	তাঞ্জু সরকার	রাবিয়া আ:	2000-01-01	\N	A+	Female	\N	01710000013	\N	সোনাপুর	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	25	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01710000013	01710000013	tamanna.skg@gmail.com	01710000013	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
02b32135-b085-4b05-a133-3838caf59341	\N	\N	2027-5-011	Nusrat Jahan	Mojib Hossain	Tanjina Akter	নুসরাত জাহান	মজিব হোসেন	তানজিনা আ:	2000-01-01	\N	A+	Female	\N	01982017399	\N	নাওতলা	Madhaiya	Chandina	Cumilla	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	8d865f01-ab2c-428f-bcf6-57b32dba0321	11	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01982017399	01982017399	nusrat.skg@gmail.com	01982017399	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
4128b790-cb11-439d-ab3d-a36f19df24ff	\N	\N	2027-1-012	Umme Amara	Abul Khayer	Asma Akter	উম্মে আমারা	আবুল খায়ের	আসমা আ:	2000-01-01	\N	A+	Female	\N	01646683985	\N	নাওতলা	Madhaiya	Chandina	Cumilla	294102be-d5dd-430f-b4e5-8b38839f72f2	03f89d59-e3e7-4c28-a59e-6a6817d1f0ff	12	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01646683985	01646683985	umme2.skg@gmail.com	01646683985	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
d9147b91-2469-4730-9a32-c57fdd39bbe3	\N	\N	2027-1-013	Tanvir	Unknown	nown	তানভীর	আননুন	নুন	2000-01-01	\N	A+	Male	\N	01607549406	\N	নাওতলা	Madhaiya	Chandina	Cumilla	294102be-d5dd-430f-b4e5-8b38839f72f2	3ee50c5e-4fc4-420c-8069-1da056fdea32	13	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01607549406	01607549406	tanvir.skg@gmail.com	01607549406	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
c712de77-41c9-4ab5-8da9-d351cc501366	\N	\N	2027-3-018	Abriya	Md. Anwar Ho.	Selina Akter	আবরিয়া	মো: আনোয়ার হো:	সেলিনা আ:	2000-01-01	\N	A+	Female	\N	01753835237	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	18	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01753835237	01753835237	abriya.skg@gmail.com	01753835237	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
40c601d8-4221-43d3-a680-03c0160d28fa	\N	\N	2027-5-012	Ayman	Farid Ahmed	Khadija Akter	আয়মান	ফরিদ আহমেদ	খাদিজা আ:	2000-01-01	\N	A+	Male	\N	01622577344	\N	নাওতলা	Madhaiya	Chandina	Cumilla	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	a04f562a-ecc0-4e2a-b748-1cd6ca40ca2a	12	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01622577344	01622577344	ayman3.skg@gmail.com	01622577344	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
acb95e80-e253-427e-9e26-58b697524d7c	\N	\N	2027-K-028	Afi	Farid Ahmed	Khadija Akter	আফি	ফরিদ আহমেদ	খাদিজা আ:	2000-01-01	\N	A+	Male	\N	01622577344	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	28	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01622577344	01622577344	afi.skg@gmail.com	01622577344	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
c4b367f7-e15b-4e2f-9a25-764e30e4629f	\N	\N	2027-K-029	Aniya	Najir	Hosneyara	আনিয়া	নজির	হোসনেয়ারা	2000-01-01	\N	A+	Female	\N	01622577344	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	29	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01622577344	01622577344	aniya.skg@gmail.com	01622577344	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
0c4f1a74-821f-4962-9083-dff68a7537d5	\N	\N	2027-N-026	Humaira	Shahporan	Nahida Sultana	হুমাইরা	শাহপরান	নাহিদা সুলতানা	2000-01-01	\N	A+	Female	\N	01859776889	\N	নাওতলা	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	26	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01859776889	01859776889	humaira.skg@gmail.com	01859776889	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
f6081819-febb-46e8-9e35-b206bc8c2093	\N	\N	2027-2-017	Junaid Ah. Habib	Junaid	 Habib	জুনাইদ আহ: হাবিব	জুনাইদ	হাবিব	2000-01-01	\N	A+	Male	\N	01763722919	\N	\N	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	17	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01763722919	01763722919	junaid.skg@gmail.com	01763722919	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
bc87deac-b5db-4919-a6f0-3d49f68272e9	\N	\N	2027-2-018	Bayjid Bostami	Bayjid	Bostami	বাইজিদ বোস্তামী	বাইজিদ	বোস্তামী	2000-01-01	\N	A+	Male	\N	01763722919	\N	\N	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	18	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01763722919	01763722919	bayjid.skg@gmail.com	01763722919	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
d4de635b-d89c-4efb-b512-8707ced9d936	\N	\N	2027-2-019	Maisha Ibne Taba	Md. Mahfujur Rah.	Tahmima	মাঈশা ইবনে তাবা	মো: মাহফুজুর রহ:	তাহমিমা	2000-01-01	\N	A+	Female	\N	01972438078	\N	\N	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	19	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01972438078	01972438078	maisha4.skg@gmail.com	01972438078	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
bf519090-1f0e-4b27-ae04-3a00821a88c3	\N	\N	2027-3-019	Joydeb Chandra Sarkar	Dilip Chandra Sarkar	Bipasha Rani	জয়দেব চন্দ্র সরকার	দিলীপ চন্দ্র সরকার	বিপাশা রানী	2000-01-01	\N	A+	Male	\N	01751545628	\N	নগর	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c973760b-38ed-49bb-b1a3-84407726ccaf	19	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01751545628	01751545628	joydeb.skg@gmail.com	01751545628	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
76125a98-97ac-4ac4-837c-c20415027f5e	\N	\N	2027-K-030	Radhika Rani Sarkar	Dilip Chandra Sarkar	Bipasha Rani	রাধিকা রানী সরকার	দিলীপ চন্দ্র সরকার	বিপাশা রানী	2000-01-01	\N	A+	Female	\N	01751545628	\N	নগর	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	30	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01751545628	01751545628	radhika.skg@gmail.com	01751545628	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
57440c61-eacc-41d6-91a4-62f14cbd3b94	\N	\N	2027-2-020	Jannatul Nur Nafija	Monir Hossain	Sharmin	জান্নাতুল নুর নাফিজা	মনির হোসেন	শারমিন	2000-01-01	\N	A+	Female	\N	01813768893	\N	নাওতলা	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	20	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01813768893	01813768893	jannatul4.skg@gmail.com	01813768893	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
d97d162b-e52a-4dbb-93c2-7967f0c1322b	\N	\N	2027-2-021	Tasin Ahmed	Abu Taleb	Farjana	তাসিন আহমেদ	আবু তালেব	ফারজানা	2000-01-01	\N	A+	Male	\N	01890770936	\N	নাওতলা	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	21	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01890770936	01890770936	tasin.skg@gmail.com	01890770936	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
5a552db5-df63-4106-901c-f8ef54402cd6	\N	\N	2027-K-031	Anika Airin	Abu Taleb	Farjana	আনিকা আইরিন	আবু তালেব	ফারজানা	2000-01-01	\N	A+	Female	\N	01890770936	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	31	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01890770936	01890770936	anika.skg@gmail.com	01890770936	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
e5054758-af9b-4f6a-9229-26e41a937e39	\N	\N	2027-4-016	Jihad Sarkar	Al Amin	Reshma Akter	জিহাদ সরকার	আল আমিন	রেশমা আ:	2000-01-01	\N	A+	Male	\N	01846419797	\N	খাসারগ্রাম	Madhaiya	Chandina	Cumilla	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	16	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01846419797	01846419797	jihad.skg@gmail.com	01846419797	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
d604792d-8adc-41ca-851c-8a31a7086317	\N	\N	2027-4-017	Tasfiya Akter Eva	Md. Hanif	Sanjida	তাসফিয়া আক্তার ইভা	মো: হানিফ	সানজিদা	2000-01-01	\N	A+	Female	\N	01336251034	\N	নাওতলা	Madhaiya	Chandina	Cumilla	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	89a88239-7be2-4cf9-986d-e1804a600832	17	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01336251034	01336251034	tasfiya.skg@gmail.com	01336251034	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
46ea2a6e-cd8d-4eec-a4c7-0700dbee601a	\N	\N	2027-1-014	Fariya Akter	Md. Hanif	Sanjida	ফারিয়া আক্তার	মো: হানিফ	সানজিদা	2000-01-01	\N	A+	Female	\N	01336251034	\N	নাওতলা	Madhaiya	Chandina	Cumilla	294102be-d5dd-430f-b4e5-8b38839f72f2	03f89d59-e3e7-4c28-a59e-6a6817d1f0ff	14	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01336251034	01336251034	fariya.skg@gmail.com	01336251034	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
32915e06-d85c-4b44-8859-10ab0fdd3be5	\N	\N	2027-K-032	Jihad Chowdhury	Ziaul Haque Chowdhury	Taniya Akter	জিহাদ চৌধুরী	জিয়াউল হক চৌধুরী	তানিয়া আ:	2000-01-01	\N	A+	Male	\N	01867545371	\N	কাশিমপুর	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	32	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01867545371	01867545371	jihad2.skg@gmail.com	01867545371	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
81bec67e-ea74-4b18-9bac-4e4828de97c5	\N	\N	2027-K-033	Forhad Reza	Abdul Alim	Mosa. Rumi	ফরহাদ রেজা	আব্দুল আলিম	মোসা: রুমি	2000-01-01	\N	A+	Male	\N	01747924844	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	33	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01747924844	01747924844	forhad.skg@gmail.com	01747924844	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
21fb4720-7355-46db-a554-23a42aa2e815	\N	\N	2027-N-027	Sumaiya Akter	Mosharaf Hossain	Ainur Begum	সুমাইয়া আক্তার	মোশারফ হোসেন	আইনুর বেগম	2000-01-01	\N	A+	Female	\N	01690137896	\N	নাওতলা	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	27	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01690137896	01690137896	sumaiya.skg@gmail.com	01690137896	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
a34b5178-9f4b-4dba-a4c5-9071b7311ee6	\N	\N	2027-4-018	Mushfika A. Taspiya	Mostofa Kamal	Mariyam	মুশফিকা আ: তাসপিয়া	মোস্তফা কামাল	মরিয়ম	2000-01-01	\N	A+	Female	\N	01843750882	\N	নাওতলা	Madhaiya	Chandina	Cumilla	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	89a88239-7be2-4cf9-986d-e1804a600832	18	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01843750882	01843750882	mushfika2.skg@gmail.com	01843750882	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
f7320f3a-7423-4881-8fa6-d0e4fbe16a51	\N	\N	2027-2-022	Ayesha Siddika	Jahirul Islam	Kulsum Akter	আয়শা সিদ্দিকা	জাহিরুল ইসলাম	কুলছুম আ:	2000-01-01	\N	A+	Female	\N	01976177815	\N	নাওতলা	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	22	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01976177815	01976177815	ayesha2.skg@gmail.com	01976177815	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
088def49-0b29-4cb5-b5aa-481645ea9814	\N	\N	2027-3-020	Ahsan Habib	Basij Uddin	Khadija Begum	আহছান হাবিব	বসিজ উদ্দিন	খাদিজা বেগম	2000-01-01	\N	A+	Male	\N	01319070624	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c973760b-38ed-49bb-b1a3-84407726ccaf	20	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01319070624	01319070624	ahsan.skg@gmail.com	01319070624	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
22d1ccd6-526a-421d-888e-064f26dc5034	\N	\N	2027-2-023	Farhan Uddin	Forhad	Nargis Akter	ফারহান উদ্দিন	ফরহাদ	নার্গিস আ:	2000-01-01	\N	A+	Male	\N	01331234735	\N	নাওতলা	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	23	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01331234735	01331234735	farhan2.skg@gmail.com	01331234735	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
fb23ce50-37e7-469e-82b2-f29187effccb	\N	\N	2027-P-020	Hujaifa	Md. Sujon	Amena Akter	হুজাইফা	মো: সুজন	আমেনা আ:	2000-01-01	\N	A+	Male	\N	01943458230	\N	কাশিমপুর	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	20	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01943458230	01943458230	hujaifa.skg@gmail.com	01943458230	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
5b53415b-e1e3-4e50-ac1d-1c1f265ce763	\N	\N	2027-P-021	Abdur Rahman	Mohammad Inamul Haque	Sanjida Akter	আব্দুর রহমান	মোহাম্মদ ইনামুল হক	সানজিদা আ:	2000-01-01	\N	A+	Male	\N	01349479431	\N	কাশিমপুর	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	21	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01349479431	01349479431	abdur2.skg@gmail.com	01349479431	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
7891b79a-a80d-4d49-828d-b9c4e4f1e423	\N	\N	2027-5-013	Ikra Akter	Ibrahim Khalil	Tahmima Akter	ইকরা আক্তার	ইব্রাহিম খলিল	তাহমিমা আক্তার	2000-01-01	\N	A+	Female	\N	01863124017	\N	নাওতলা	Madhaiya	Chandina	Cumilla	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	8d865f01-ab2c-428f-bcf6-57b32dba0321	13	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01863124017	01863124017	ikra.skg@gmail.com	01863124017	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
4420f43f-a9a6-42dc-8cb3-4ff9a20c5b29	\N	\N	2027-P-022	Arhi Is. Numaira	Arif	Naharin Akter	আরহী ইস: নুমাইরা	আরিফ	নাহারিন আক্তার	2000-01-01	\N	A+	Female	\N	01874195822	\N	কাশিমপুর	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	baa38fc4-96dd-4346-a56a-2b5b5b79fab8	22	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01874195822	01874195822	arhi.skg@gmail.com	01874195822	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
982a088e-e8a0-442c-a19a-099c03e80edf	\N	\N	2027-2-024	Umme Umaira Jahan	Motaleb Ho.	Sabikun Nahar	উম্মে উমাইরা জাহান	মোতালেব হো:	সাবিকুন নাহার	2000-01-01	\N	A+	Female	\N	01752184779	\N	\N	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	24	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01752184779	01752184779	umme3.skg@gmail.com	01752184779	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
9481c967-2da1-4ed3-995c-139b2d063a46	\N	\N	2027-K-034	Abdur Rahman	Md. Hafizullah	Ayesha Akter	আব্দুর রহমান	মো: হাফিজুল্লাহ	আয়শা আক্তার	2000-01-01	\N	A+	Male	\N	01936320482	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	34	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01936320482	01936320482	abdur3.skg@gmail.com	01936320482	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
68fa3936-c8ae-4c41-ac9b-981fdf5cd72c	\N	\N	2027-N-028	Murtahin Ah.	Abu Musa	Roksana Akter	মুরতাহিন আহ:	আবু মুছা	রোকসানা আক্তার	2000-01-01	\N	A+	Male	\N	01836156020	\N	নাওতলা	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	28	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01836156020	01836156020	murtahin.skg@gmail.com	01836156020	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
79d76ae9-b669-4ff8-98b4-eef6ba423aa1	\N	\N	2027-3-021	Hafsa Ahmed	Abu Musa	Roksana Akter	হাফসা আহমেদ	আবু মুছা	রোকসানা আ:	2000-01-01	\N	A+	Female	\N	01836156020	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	21	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01836156020	01836156020	hafsa.skg@gmail.com	01836156020	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
0b7195df-bf32-480d-9a37-167d9e2575ca	\N	\N	2027-5-014	Mursalin Ah. Rafsan	Abu Musa	Roksana Akter	মুরসালিন আহ: রাফসান	আবু মুছা	রোকসানা আ:	2000-01-01	\N	A+	Male	\N	01836156020	\N	নাওতলা	Madhaiya	Chandina	Cumilla	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	a04f562a-ecc0-4e2a-b748-1cd6ca40ca2a	14	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01836156020	01836156020	mursalin.skg@gmail.com	01836156020	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
732e66b5-7964-445a-9ca6-c8a368ac8691	\N	\N	2027-K-035	Arifa	Alamgir	Shiuli Akter	আরিফা	আলমগীর	শিউলী আ:	2000-01-01	\N	A+	Female	\N	01876700648	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	35	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01876700648	01876700648	arifa.skg@gmail.com	01876700648	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
3f7361d5-8311-457d-b0bd-63357274640d	\N	\N	2027-2-025	Arafat	Alamgir	Shiuli Akter	আরাফাত	আলমগীর	শিউলী আ:	2000-01-01	\N	A+	Male	\N	01876700648	\N	নাওতলা	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	25	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01876700648	01876700648	arafat3.skg@gmail.com	01876700648	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
ffd579f4-049e-474f-acf3-4ecfd8ef0d09	\N	\N	2027-1-015	Mariyam Sultana	Kawsar Kazi	Fatema Akter	মরিয়ম সুলতানা	কাউছার কাজী	ফাতেমা আক্তার	2000-01-01	\N	A+	Female	\N	01876285112	\N	কাজিপাড়া	Madhaiya	Chandina	Cumilla	294102be-d5dd-430f-b4e5-8b38839f72f2	03f89d59-e3e7-4c28-a59e-6a6817d1f0ff	15	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01876285112	01876285112	mariyam4.skg@gmail.com	01876285112	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
b0478449-1efb-4c62-9050-0d9e2838f3fc	\N	\N	2027-1-016	Yunus	Md. Alam	Najma Akter	ইউনুস	মো: আলম	নাজমা আক্তার	2000-01-01	\N	A+	Male	\N	01856032110	\N	নাওতলা	Madhaiya	Chandina	Cumilla	294102be-d5dd-430f-b4e5-8b38839f72f2	3ee50c5e-4fc4-420c-8069-1da056fdea32	16	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01856032110	01856032110	yunus.skg@gmail.com	01856032110	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
9cffcc9a-b6ed-4b0c-abbf-aef4020da5fd	\N	\N	2027-P-023	Tahmid Ismail	Ismail Ho.	Taniya Akter	তাহমিদ ইসমাইল	ইসমাইল হো:	তানিয়া আক্তার	2000-01-01	\N	A+	Male	\N	01845784659	\N	নাওতলা	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	23	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01845784659	01845784659	tahmid2.skg@gmail.com	01845784659	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
0676042b-7744-454b-a398-e1bd3e490ca2	\N	\N	2027-P-024	Yasin Arafat	Nurul Islam	Kajol Rekha	ইয়াসিন আরাফাত	নুরুল ইসলাম	কাজল রেখা	2000-01-01	\N	A+	Male	\N	01608082499	\N	নাওতলা	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	24	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01608082499	01608082499	yasin.skg@gmail.com	01608082499	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
21982cf7-1c7a-496e-86a6-ca05f7d79806	\N	\N	2027-K-036	Alif Hossain	Nurul Is.	Kajol Rekha	আলিফ হোসেন	নুরুল ইস:	কাজল রেখা	2000-01-01	\N	A+	Male	\N	01608082499	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	36	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01608082499	01608082499	alif.skg@gmail.com	01608082499	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
4760ae0a-3671-4367-97d7-c16557b0b5eb	\N	\N	2027-3-022	Safayetur Rah.	Mijanur Rah.	Sharmin Akter	সাফায়েতুর রহ:	মিজানুর রহ:	শারমিন আক্তার	2000-01-01	\N	A+	Male	\N	01838575482	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c973760b-38ed-49bb-b1a3-84407726ccaf	22	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01838575482	01838575482	safayetur.skg@gmail.com	01838575482	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
d20efc43-376e-43c3-954e-f1780c14764d	\N	\N	2027-P-025	Tamim Ahmed	Belal Ah.	Ruma Begum	তামিম আহমেদ	বেলাল আহ:	রুমা বেগম	2000-01-01	\N	A+	Male	\N	01627122714	\N	নাওতলা	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	25	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01627122714	01627122714	tamim2.skg@gmail.com	01627122714	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
500e5178-fa99-4396-84e0-d23aabf1ff1d	\N	\N	2027-P-026	Hujaifa Jahan	Abdul Halim	Fatema Akter	হুজাইফা জাহান	আব্দুল হালিম	ফাতেমা আক্তার	2000-01-01	\N	A+	Female	\N	01613888096	\N	নাওতলা	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	baa38fc4-96dd-4346-a56a-2b5b5b79fab8	26	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01613888096	01613888096	hujaifa2.skg@gmail.com	01613888096	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
05ef2f50-5983-49aa-80b0-41d9076e7deb	\N	\N	2027-N-029	Najifa Akter	Nasir Hossain	Sumi Akter	নাজিফা আক্তার	নাসির হোসেন	সুমি আক্তার	2000-01-01	\N	A+	Female	\N	01889331877	\N	নাওতলা	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	29	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01889331877	01889331877	najifa.skg@gmail.com	01889331877	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
2be21839-4288-46e4-8059-6f73ccc3e005	\N	\N	2027-P-027	Ashraful Ah.	Abul Hashem	Rojina Akter	আশরাফুল আহ:	আবুল হাসেম	রোজিনা আ:	2000-01-01	\N	A+	Male	\N	01865454206	\N	নাওতলা	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	2c5b1ddb-ab60-48e1-9cab-ae33bf8f8840	27	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01865454206	01865454206	ashraful.skg@gmail.com	01865454206	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
4d2d3dfb-988e-4f64-a61e-1ec8aea8dc3f	\N	\N	2027-1-017	Nusrat Fariha	Mohammad Munshi	Fatema Akter	নুসরাত ফারিহা	মোহাম্মদ মুন্সী	ফাতেমা আক্তার	2000-01-01	\N	A+	Female	\N	01836683255	\N	নাওতলা	Madhaiya	Chandina	Cumilla	294102be-d5dd-430f-b4e5-8b38839f72f2	03f89d59-e3e7-4c28-a59e-6a6817d1f0ff	17	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01836683255	01836683255	nusrat2.skg@gmail.com	01836683255	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
0aad4672-a820-48e2-a652-863592a3a648	\N	\N	2027-5-015	Tawhid Islam	Rafiqul Is.	Tahmina Akter	তাওহীদ ইসলাম	রফিকুল ইস:	তাহমিনা আ:	2000-01-01	\N	A+	Male	\N	01878805117	\N	নাওতলা	Madhaiya	Chandina	Cumilla	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	a04f562a-ecc0-4e2a-b748-1cd6ca40ca2a	15	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01878805117	01878805117	tawhid.skg@gmail.com	01878805117	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
2d4aee31-eeb1-4a81-924d-9dc2c8a013a3	\N	\N	2027-K-037	Umme Hafsa	Habib	Rekha Akter	উম্মে হাফসা	হাবিব	রেখা আ:	2000-01-01	\N	A+	Female	\N	01925822010	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	37	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01925822010	01925822010	umme4.skg@gmail.com	01925822010	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
5d25a2e4-f749-4ba4-8d8b-e1a5bb7d294f	\N	\N	2027-1-018	Adiba Sultana	Iqbal Ho.	Jahanara Begum	আদিবা সুলতানা	ইকবাল হো:	জাহানারা বেগম	2000-01-01	\N	A+	Female	\N	01872560996	\N	নাওতলা	Madhaiya	Chandina	Cumilla	294102be-d5dd-430f-b4e5-8b38839f72f2	03f89d59-e3e7-4c28-a59e-6a6817d1f0ff	18	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01872560996	01872560996	adiba4.skg@gmail.com	01872560996	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
60da2f4d-ad48-45bb-9e5e-20f20306a494	\N	\N	2027-P-028	Ayesha Siddika	Al Amin	Sabikun Nahar Akter	আয়েশা সিদ্দিকা	আল আমিন	সাবিকুন নাহার আক্তার	2000-01-01	\N	A+	Female	\N	01325160093	\N	নাওতলা	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	baa38fc4-96dd-4346-a56a-2b5b5b79fab8	28	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01325160093	01325160093	ayesha3.skg@gmail.com	01325160093	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
e502f600-2cd8-4abe-a5ab-de06c47a506d	\N	\N	2027-2-026	Shifa Islam	Shahin Alam	Jannatul Ferdous	শিফা ইসলাম	শাহীন আলম	জান্নাতুল ফেরদৌস	2000-01-01	\N	A+	Female	\N	01837910663	\N	নাওতলা	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	26	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01837910663	01837910663	shifa.skg@gmail.com	01837910663	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
1d1b302a-5059-4252-8b92-4c14674f99a4	\N	\N	2027-3-023	Tanjid Is. Miraj	Kamal Ho.	Mousumi Akter	তানজিদ ইস: মিরাজ	কামাল হো:	মৌসুমী আক্তার	2000-01-01	\N	A+	Male	\N	01828664795	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c973760b-38ed-49bb-b1a3-84407726ccaf	23	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01828664795	01828664795	tanjid.skg@gmail.com	01828664795	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
7cfa1a8f-3ad0-4984-b6ab-e15779fafa91	\N	\N	2027-2-027	S. A. Farabi	S. M. Sumon	Lutfur Rahman	এস. আ: ফারাবি	এস. এম. সুমন	লুৎফুর রহমান	2000-01-01	\N	A+	Male	\N	01611653998	\N	নাওতলা	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	27	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01611653998	01611653998	s.skg@gmail.com	01611653998	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
59ffd95f-7de2-458f-b260-792663381064	\N	\N	2027-K-038	Samiya Sultana	Sohel Rana	Mahmuda Akter	সামিয়া সুলতানা	সোহেল রানা	মাহমুদা আক্তার	2000-01-01	\N	A+	Female	\N	01854272736	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	38	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01854272736	01854272736	samiya5.skg@gmail.com	01854272736	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
10c7b459-f19c-46cd-9a1a-c38e93afa46e	\N	\N	2027-3-024	Sohana	Sohel Rana	Mahmuda Akter	সোহানা	সোহেল রানা	মাহমুদা আ:	2000-01-01	\N	A+	Female	\N	01854272736	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	24	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01854272736	01854272736	sohana.skg@gmail.com	01854272736	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
80338c49-1f01-4476-9a63-24d50d689252	\N	\N	2027-3-025	Rayhan Ahmed	Tarek	Shamsunnahar Rupa	রায়হান আহমেদ	তারেক	শামছুন্নাহার রূপা	2000-01-01	\N	A+	Male	\N	01872545166	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c973760b-38ed-49bb-b1a3-84407726ccaf	25	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01872545166	01872545166	rayhan.skg@gmail.com	01872545166	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
e5373676-d4cd-4c15-a38e-bcdeef693ae2	\N	\N	2027-5-016	Rafsan Ahmed	Tarek	Shamsunnahar Rupa	রাফসান আহমেদ	তারেক	শামছুন্নাহার রূপা	2000-01-01	\N	A+	Male	\N	01872545166	\N	নাওতলা	Madhaiya	Chandina	Cumilla	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	a04f562a-ecc0-4e2a-b748-1cd6ca40ca2a	16	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01872545166	01872545166	rafsan2.skg@gmail.com	01872545166	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
a120c8fb-4d64-48d4-8ff6-6179ba7ff29f	\N	\N	2027-K-039	Ikram	Emdadul	Halima	ইকরাম	এমদাদুল	হালিমা	2000-01-01	\N	A+	Male	\N	01710000014	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	39	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01710000014	01710000014	ikram.skg@gmail.com	01710000014	\N	active	2026-12-23 09:12:23.661042+00	2026-12-23 09:12:23.661042+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
d4d17d59-bffd-47f2-a025-6253242a3f2a	\N	\N	2027-N-030	Israt Jahan	Imam Hasan	Rimpa Akter	ইসরাত জাহান	ইমাম হাছান	রিম্পা আক্তার	2000-01-01	\N	A+	Female	\N	01819421130	\N	বকইট	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	30	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01819421130	01819421130	israt2.skg@gmail.com	01819421130	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
0811dd56-f763-4cb2-b641-5bdb6cd494d8	\N	\N	2027-2-028	Nusrat Jahan	Al Amin	Shamima Akter	নুসরাত জাহান	আল আমিন	শামীমা আ:	2000-01-01	\N	A+	Female	\N	00168988638	\N	নাওতলা	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	28	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	00168988638	00168988638	nusrat3.skg@gmail.com	00168988638	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
8bd011c1-e09f-4814-9abb-1285ab540342	\N	\N	2027-P-029	Humaira Jahan	Al Amin	Shamima Akter	হুমাইরা জাহান	আল আমিন	শামীমা আ:	2000-01-01	\N	A+	Female	\N	00168988638	\N	নাওতলা	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	baa38fc4-96dd-4346-a56a-2b5b5b79fab8	29	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	00168988638	00168988638	humaira2.skg@gmail.com	00168988638	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
e7647964-fb74-4993-b30d-e78be4c5c49c	\N	\N	2027-N-031	Maymuna Akter	Md. Selim	Liza Akter	মায়মুনা আক্তার	মো: সেলিম	লিজা আক্তার	2000-01-01	\N	A+	Female	\N	01853331252	\N	নাওতলা	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	31	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01853331252	01853331252	maymuna.skg@gmail.com	01853331252	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
73012f10-421d-4da3-9520-79dfabe241c9	\N	\N	2027-4-019	Abdul Al Fahad	Faruk Mia	Rahima Akter	আব্দুল আল ফাহাদ	ফারুক মিয়া	রহিমা আক্তার	2000-01-01	\N	A+	Male	\N	01760811107	\N	নাওতলা	Madhaiya	Chandina	Cumilla	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	19	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01760811107	01760811107	abdul3.skg@gmail.com	01760811107	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
5cdd7810-8a92-4eba-9c5c-2aa5c6c5f0db	\N	\N	2027-K-040	Abdul Ahad	Faruk Mia	Rahima Akter	আব্দুল আহাদ	ফারুক মিয়া	রহিমা আক্তার	2000-01-01	\N	A+	Male	\N	01760811107	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	40	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01760811107	01760811107	abdul4.skg@gmail.com	01760811107	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
58cab1c8-52f9-41f1-9367-bcaa502619d7	\N	\N	2027-3-026	Moshiur Rahman	Selim Reza	Melina Akter	মশিউর রহমান	সেলিম রেজা	মেলিনা আক্তার	2000-01-01	\N	A+	Male	\N	01829427134	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c973760b-38ed-49bb-b1a3-84407726ccaf	26	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01829427134	01829427134	moshiur.skg@gmail.com	01829427134	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
08ff35d6-440b-48d0-9f80-82d5fc0d401e	\N	\N	2027-N-032	Mithila A. Jannat	Sumon Ahmed	Halima	মিথিলা আ: জান্নাত	সুমন আহমেদ	হালিমা	2000-01-01	\N	A+	Female	\N	01742892598	\N	নাওতলা	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	32	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01742892598	01742892598	mithila.skg@gmail.com	01742892598	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
4f7e060b-ab58-49c1-b05c-1fd509622965	\N	\N	2027-P-030	Naifa Islam	Badiul Alam	Nurunahar	নাইফা ইসলাম	বদিউল আলম	নুরুনাহার	2000-01-01	\N	A+	Female	\N	01633123664	\N	নাওতলা	Madhaiya	Chandina	Cumilla	050ecbc4-9b09-4cec-a926-e405dd8cec42	baa38fc4-96dd-4346-a56a-2b5b5b79fab8	30	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01633123664	01633123664	naifa.skg@gmail.com	01633123664	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
ee7c56e5-3541-4909-8c1f-81ef70f608a0	\N	\N	2027-5-017	Aradhya Rani Roy	Babul Chandra Roy	Lipi Rani Shil	আরাধ্য রানী রায়	বাবুল চন্দ্র রায়	লিপি রানী শীল	2000-01-01	\N	A+	Female	\N	01924278810	\N	নাওতলা	Madhaiya	Chandina	Cumilla	1166219d-4e4a-4b2f-8fd3-1e8bb1b14cb0	8d865f01-ab2c-428f-bcf6-57b32dba0321	17	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01924278810	01924278810	aradhya.skg@gmail.com	01924278810	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
ec795ee2-6d46-4f09-9d88-74bf8e121b11	\N	\N	2027-3-027	Nusrat Jahan	Anwar Hossain	Fahima Akter	নুসরাত জাহান	আনোয়ার হুসাইন	ফাহিমা আক্তার	2000-01-01	\N	A+	Female	\N	01946849150	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	27	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01946849150	01946849150	nusrat4.skg@gmail.com	01946849150	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
14414cf7-7aa9-426c-88ca-fe2bcd05a0ae	\N	\N	2027-K-041	Marjana Akter	Saiful Is.	Lipi Akter	মারজানা আ:	সাইফুল ইস:	লিপি আক্তার	2000-01-01	\N	A+	Female	\N	01710000015	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	41	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01710000015	01710000015	marjana.skg@gmail.com	01710000015	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
642cee6e-990a-4c17-99f9-193888292a76	\N	\N	2027-4-020	Nusrat Jahan	Saiful Is.	Shahina Akter	নুসরাত জাহান	সাইফুল ইস:	শাহিনা আক্তার	2000-01-01	\N	A+	Female	\N	01855923707	\N	নাওতলা	Madhaiya	Chandina	Cumilla	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	89a88239-7be2-4cf9-986d-e1804a600832	20	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01855923707	01855923707	nusrat5.skg@gmail.com	01855923707	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
59636a12-4105-46ac-818f-396b11e0992a	\N	\N	2027-3-028	Rabeya	Sahidul Islam	Rehana Akter	রাবেয়া	সহিদুল ইসলাম	রেহানা আক্তার	2000-01-01	\N	A+	Female	\N	01316362124	\N	কাশিমপুর	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	28	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01316362124	01316362124	rabeya.skg@gmail.com	01316362124	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
fcd562fb-b910-4d3a-9f4d-9dc4a5682767	\N	\N	2027-N-033	Rayhan Jamil	Md. Hanif	Sumi Akter	রায়হান জামিল	মো: হানিফ	সুমি আক্তার	2000-01-01	\N	A+	Male	\N	01625563708	\N	নাওতলা	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	33	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01625563708	01625563708	rayhan2.skg@gmail.com	01625563708	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
89c94e27-713e-4c86-b70e-bdbbc6a3a087	\N	\N	2027-1-019	Abraham Ahmed	Md. Hanif	Sumi Akter	আব্রাহাম আহমেদ	মো: হানিফ	সুমি আক্তার	2000-01-01	\N	A+	Male	\N	01625563708	\N	নাওতলা	Madhaiya	Chandina	Cumilla	294102be-d5dd-430f-b4e5-8b38839f72f2	3ee50c5e-4fc4-420c-8069-1da056fdea32	19	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01625563708	01625563708	abraham.skg@gmail.com	01625563708	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
fdbaa468-4a7b-4795-8fa2-9204a6a98cfd	\N	\N	2027-K-042	Abdur Rahman	Mojaffar Ho.	Jumu Akter	আব্দুর রহমান	মোজাফফর হো:	জুমু আক্তার	2000-01-01	\N	A+	Male	\N	01912787169	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	f1bd4360-25e6-4bf1-a16c-e8fec65f4230	42	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01912787169	01912787169	abdur4.skg@gmail.com	01912787169	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
16a1fc09-b9dc-4b92-a07f-9cf2e47f9c7a	\N	\N	2027-N-034	Tahmida Akter	Billal Hossain	Marufa	তাহমিদা আক্তার	বিল্লাল হোসেন	মারুফা	2000-01-01	\N	A+	Female	\N	01912787169	\N	নাওতলা	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	34	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01912787169	01912787169	tahmida.skg@gmail.com	01912787169	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
ccba53c7-086e-4279-978c-69f3f86de7cd	\N	\N	2027-2-029	Farhana Akter	Delowar Ho.	Tanjina Akter	ফারহানা আ:	দেলোয়ার হো:	তানজিনা আ:	2000-01-01	\N	A+	Female	\N	01735376393	\N	নাওতলা	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	29	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01735376393	01735376393	farhana.skg@gmail.com	01735376393	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
44fb9dda-7fee-4aa9-b2dd-db3af78e25c7	\N	\N	2027-K-043	Toyeba Akter	Delowar Ho.	Tanjina Akter	তয়েবা আক্তার	দেলোয়ার হো:	তানজিনা আ:	2000-01-01	\N	A+	Female	\N	01735376393	\N	নাওতলা	Madhaiya	Chandina	Cumilla	ab577941-cb89-4c24-80cb-fd9ae90fceaf	ab936cbe-c3c2-45e4-9cf3-2af0077fa8b4	43	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01735376393	01735376393	toyeba.skg@gmail.com	01735376393	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
f5e53e54-f76d-47bd-907b-56971215c783	\N	\N	2027-2-030	Rafiqul Is.	Mamud Sarkar	Roksana Akter	রফিকুল ইস:	মামুদ সরকার	রোকসানা আ:	2000-01-01	\N	A+	Male	\N	01745782160	\N	কাশিমপুর	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	30	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01745782160	01745782160	rafiqul.skg@gmail.com	01745782160	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
c161d428-2963-4481-8293-8e297cfe6471	\N	\N	2027-N-035	Md. Abdullah	Mamud Sarkar	Roksana Akter	মো: আব্দুল্লাহ	মামুদ সরকার	রোকসানা আ:	2000-01-01	\N	A+	Male	\N	01745782160	\N	কাশিমপুর	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	a0d3a273-2eb0-49b7-b7ab-ceb9ec51ff3e	35	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01745782160	01745782160	abdullah10.skg@gmail.com	01745782160	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
a14156ae-1d07-496d-a326-fcfa6f3caf32	\N	\N	2027-N-036	Marjana Is. Merin	Mosharaf Ho.	Mosa. Mim	মারজানা ইস: মেরিন	মোশারফ হো:	মোসা: মিম	2000-01-01	\N	A+	Female	\N	01836838488	\N	নাওতলা	Madhaiya	Chandina	Cumilla	0c7d468d-10ff-4e26-ad44-225455e18933	fefc6396-ce7d-48f4-8ed2-e75130e503a5	36	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01836838488	01836838488	marjana2.skg@gmail.com	01836838488	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
5d10201a-9a66-4c4c-abc1-7b1337b64d47	\N	\N	2027-4-021	Shahporan	Md. Hanif	Jesmin	শাহপরান	মো: হানিফ	জেসমিন	2000-01-01	\N	A+	Male	\N	01922420068	\N	নাওতলা	Madhaiya	Chandina	Cumilla	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	21	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01922420068	01922420068	shahporan.skg@gmail.com	01922420068	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
c57eb180-7b08-49a2-811e-18da6534251c	\N	\N	2027-1-020	Atoa Goni	Osman Goni	Mahfuza	আতোয়া গনি	ওসমান গনি	মাহফুজা	2000-01-01	\N	A+	Female	\N	01883537653	\N	নাওতলা	Madhaiya	Chandina	Cumilla	294102be-d5dd-430f-b4e5-8b38839f72f2	03f89d59-e3e7-4c28-a59e-6a6817d1f0ff	20	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01883537653	01883537653	atoa2.skg@gmail.com	01883537653	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
d737b4f9-fa7a-4d5a-98c2-aca7f4bec1bd	\N	\N	2027-2-031	Abdullah Al Amin	Moniruzzaman	Soniya Akter	আব্দুল্লাহ আল আমিন	মনিরুজ্জামান	সোনিয়া আ:	2000-01-01	\N	A+	Male	\N	01710000016	\N	তৃকনগর	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	78a874d5-5a6d-403c-87e3-d090aad6ac4c	31	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01710000016	01710000016	abdullah11.skg@gmail.com	01710000016	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
f83f5df1-9328-467c-82d1-d5fb7bba350c	\N	\N	2027-1-021	Labib Mahmud Mafi	Note	none	লাবিব মাহমুদ মাফি	নোট	নান	2000-01-01	\N	A+	Male	\N	01974081912	\N	\N	Madhaiya	Chandina	Cumilla	294102be-d5dd-430f-b4e5-8b38839f72f2	3ee50c5e-4fc4-420c-8069-1da056fdea32	21	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01974081912	01974081912	labib.skg@gmail.com	01974081912	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
4b053ee5-1c29-40e1-86b1-dfadf21196bc	\N	\N	2027-1-022	Sidratul Muntaha	Ibrahim Khalil	Mariyam Akter	সিদরাতুল মুনতাহা	ইব্রাহিম খলিল	মরিয়ম আক্তার	2000-01-01	\N	A+	Female	\N	01897825730	\N	\N	Madhaiya	Chandina	Cumilla	294102be-d5dd-430f-b4e5-8b38839f72f2	03f89d59-e3e7-4c28-a59e-6a6817d1f0ff	22	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01897825730	01897825730	sidratul.skg@gmail.com	01897825730	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
21e45d17-4b3a-4942-9a1b-175d7589bebd	\N	\N	2027-2-032	Toma Rani Sarkar	Sujon Sarkar	Konika Rani Sar.	তমা রানী সরকার	সুজন সরকার	কনিকা রানী সর:	2000-01-01	\N	A+	Female	\N	01790975344	\N	কাশিমপুর	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	32	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01790975344	01790975344	toma.skg@gmail.com	01790975344	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
d92179db-249d-47bd-91e1-bb10922d4765	\N	\N	2027-3-029	Noha Akter	Jakir Hossain	Shilpi Akter	নোহা আক্তার	জাকির হোসেন	শিল্পি আ:	2000-01-01	\N	A+	Female	\N	01304414689	\N	নাওতলা	Madhaiya	Chandina	Cumilla	a38e0e44-2223-48b2-b2f6-3a57d7cbe6a8	c931f91b-a6a7-4223-838a-d671fbf897fc	29	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01304414689	01304414689	noha.skg@gmail.com	01304414689	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
fe3ea042-f226-43dc-ac7b-a89fb4057443	\N	\N	2027-4-022	Bayjid Ahmed	Akter Ho.	Halima	বাইজিদ আহমেদ	আকতার হো:	হালিমা	2000-01-01	\N	A+	Male	\N	01839993814	\N	নাওতলা	Madhaiya	Chandina	Cumilla	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	632675f7-c3d6-4902-a7e1-eea794bbb29e	22	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01839993814	01839993814	bayjid2.skg@gmail.com	01839993814	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
4d9f559d-674c-4e5f-a51c-21d5d0a48e58	\N	\N	2027-4-023	Ilma Akter	Amir Hossain	Khaleda	ইলমা আক্তার	আমির হোসেন	খালেদা	2000-01-01	\N	A+	Female	\N	01778487536	\N	নাওতলা	Madhaiya	Chandina	Cumilla	f00b9768-b72a-49a1-89cf-3813e5ca2a4d	89a88239-7be2-4cf9-986d-e1804a600832	23	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01778487536	01778487536	ilma.skg@gmail.com	01778487536	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
122fea12-9a95-40ff-9063-b85e4668fa49	\N	\N	2027-2-033	Mim Akter	Masud	Shiuli	মিম আক্তার	মাসুদ	শিউলী	2000-01-01	\N	A+	Female	\N	01861191491	\N	নাওতলা	Madhaiya	Chandina	Cumilla	9f2c04d6-b6c4-4621-b371-0698bd8d8a44	649ea269-6e4f-40f4-8506-8eccfc1073e6	33	df0d6715-a9cf-402f-976d-267bb2d280e1	2026-12-23	01861191491	01861191491	mim.skg@gmail.com	01861191491	\N	active	2026-12-23 09:12:24.443562+00	2026-12-23 09:12:24.443562+00	\N	\N	\N	\N	\N	\N	\N	\N	\N	\N
\.


--
-- Data for Name: subjects; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.subjects (id, organization_id, name, code, class_id, created_at, subject_type) FROM stdin;
\.


--
-- Data for Name: teacher_profiles; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.teacher_profiles (id, user_id, school_id, name, email, phone, role, created_at) FROM stdin;
\.


--
-- Data for Name: vouchers; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.vouchers (id, voucher_no, voucher_type, voucher_date, financial_account_id, total_amount, paid_to_received_from, reference_no, narration, created_by, created_at) FROM stdin;
\.


--
-- Data for Name: year_rollover_log; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.year_rollover_log (id, source_year_id, target_year_id, step, status, detail, executed_at, executed_by) FROM stdin;
\.


--
-- Name: school_settings_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.school_settings_id_seq', 1, false);


--
-- Name: teacher_profiles_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.teacher_profiles_id_seq', 1, false);


--
-- Name: academic_years academic_years_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.academic_years
    ADD CONSTRAINT academic_years_pkey PRIMARY KEY (id);


--
-- Name: account_credentials account_credentials_email_unique; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.account_credentials
    ADD CONSTRAINT account_credentials_email_unique UNIQUE (email);


--
-- Name: account_credentials account_credentials_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.account_credentials
    ADD CONSTRAINT account_credentials_pkey PRIMARY KEY (id);


--
-- Name: address_districts address_districts_name_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.address_districts
    ADD CONSTRAINT address_districts_name_key UNIQUE (name);


--
-- Name: address_districts address_districts_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.address_districts
    ADD CONSTRAINT address_districts_pkey PRIMARY KEY (id);


--
-- Name: address_police_stations address_police_stations_name_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.address_police_stations
    ADD CONSTRAINT address_police_stations_name_key UNIQUE (name);


--
-- Name: address_police_stations address_police_stations_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.address_police_stations
    ADD CONSTRAINT address_police_stations_pkey PRIMARY KEY (id);


--
-- Name: address_post_offices address_post_offices_name_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.address_post_offices
    ADD CONSTRAINT address_post_offices_name_key UNIQUE (name);


--
-- Name: address_post_offices address_post_offices_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.address_post_offices
    ADD CONSTRAINT address_post_offices_pkey PRIMARY KEY (id);


--
-- Name: address_villages address_villages_name_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.address_villages
    ADD CONSTRAINT address_villages_name_key UNIQUE (name);


--
-- Name: address_villages address_villages_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.address_villages
    ADD CONSTRAINT address_villages_pkey PRIMARY KEY (id);


--
-- Name: advance_installments advance_installments_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.advance_installments
    ADD CONSTRAINT advance_installments_pkey PRIMARY KEY (id);


--
-- Name: advance_payments advance_payments_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.advance_payments
    ADD CONSTRAINT advance_payments_pkey PRIMARY KEY (id);


--
-- Name: attendance_holidays attendance_holidays_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.attendance_holidays
    ADD CONSTRAINT attendance_holidays_pkey PRIMARY KEY (id);


--
-- Name: attendance_settings attendance_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.attendance_settings
    ADD CONSTRAINT attendance_settings_pkey PRIMARY KEY (id);


--
-- Name: audit_logs audit_logs_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.audit_logs
    ADD CONSTRAINT audit_logs_pkey PRIMARY KEY (id);


--
-- Name: certificate_templates certificate_templates_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.certificate_templates
    ADD CONSTRAINT certificate_templates_pkey PRIMARY KEY (id);


--
-- Name: chart_of_accounts chart_of_accounts_code_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.chart_of_accounts
    ADD CONSTRAINT chart_of_accounts_code_key UNIQUE (code);


--
-- Name: chart_of_accounts chart_of_accounts_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.chart_of_accounts
    ADD CONSTRAINT chart_of_accounts_pkey PRIMARY KEY (id);


--
-- Name: classes classes_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.classes
    ADD CONSTRAINT classes_pkey PRIMARY KEY (id);


--
-- Name: compiled_results compiled_results_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.compiled_results
    ADD CONSTRAINT compiled_results_pkey PRIMARY KEY (id);


--
-- Name: compiled_results compiled_results_student_id_term_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.compiled_results
    ADD CONSTRAINT compiled_results_student_id_term_id_key UNIQUE (student_id, term_id);


--
-- Name: download_items download_items_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.download_items
    ADD CONSTRAINT download_items_pkey PRIMARY KEY (id);


--
-- Name: exam_settings_new exam_settings_new_academic_year_id_setting_key_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.exam_settings_new
    ADD CONSTRAINT exam_settings_new_academic_year_id_setting_key_key UNIQUE (academic_year_id, setting_key);


--
-- Name: exam_settings_new exam_settings_new_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.exam_settings_new
    ADD CONSTRAINT exam_settings_new_pkey PRIMARY KEY (id);


--
-- Name: exam_subjects exam_subjects_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.exam_subjects
    ADD CONSTRAINT exam_subjects_pkey PRIMARY KEY (id);


--
-- Name: exam_subjects exam_subjects_term_id_class_id_section_id_subject_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.exam_subjects
    ADD CONSTRAINT exam_subjects_term_id_class_id_section_id_subject_id_key UNIQUE (term_id, class_id, section_id, subject_id);


--
-- Name: exam_terms exam_terms_academic_year_id_term_code_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.exam_terms
    ADD CONSTRAINT exam_terms_academic_year_id_term_code_key UNIQUE (academic_year_id, term_code);


--
-- Name: exam_terms exam_terms_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.exam_terms
    ADD CONSTRAINT exam_terms_pkey PRIMARY KEY (id);


--
-- Name: expense_heads expense_heads_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.expense_heads
    ADD CONSTRAINT expense_heads_pkey PRIMARY KEY (id);


--
-- Name: fee_assignment_history fee_assignment_history_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_assignment_history
    ADD CONSTRAINT fee_assignment_history_pkey PRIMARY KEY (id);


--
-- Name: fee_categories fee_categories_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_categories
    ADD CONSTRAINT fee_categories_pkey PRIMARY KEY (id);


--
-- Name: fee_discounts fee_discounts_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_discounts
    ADD CONSTRAINT fee_discounts_pkey PRIMARY KEY (id);


--
-- Name: fee_invoice_items fee_invoice_items_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_invoice_items
    ADD CONSTRAINT fee_invoice_items_pkey PRIMARY KEY (id);


--
-- Name: fee_invoices fee_invoices_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_invoices
    ADD CONSTRAINT fee_invoices_pkey PRIMARY KEY (id);


--
-- Name: fee_payments fee_payments_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_payments
    ADD CONSTRAINT fee_payments_pkey PRIMARY KEY (id);


--
-- Name: fee_payments fee_payments_receipt_no_unique; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_payments
    ADD CONSTRAINT fee_payments_receipt_no_unique UNIQUE (receipt_no);


--
-- Name: fee_structure_items fee_structure_items_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_structure_items
    ADD CONSTRAINT fee_structure_items_pkey PRIMARY KEY (id);


--
-- Name: fee_structure_versions fee_structure_versions_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_structure_versions
    ADD CONSTRAINT fee_structure_versions_pkey PRIMARY KEY (id);


--
-- Name: fee_structures fee_structures_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_structures
    ADD CONSTRAINT fee_structures_pkey PRIMARY KEY (id);


--
-- Name: fee_student_assignments fee_student_assignments_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_student_assignments
    ADD CONSTRAINT fee_student_assignments_pkey PRIMARY KEY (id);


--
-- Name: fee_transactions fee_transactions_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_transactions
    ADD CONSTRAINT fee_transactions_pkey PRIMARY KEY (id);


--
-- Name: fee_transactions fee_transactions_receipt_no_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_transactions
    ADD CONSTRAINT fee_transactions_receipt_no_key UNIQUE (receipt_no);


--
-- Name: finance_heads finance_heads_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.finance_heads
    ADD CONSTRAINT finance_heads_pkey PRIMARY KEY (id);


--
-- Name: finance_transactions finance_transactions_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.finance_transactions
    ADD CONSTRAINT finance_transactions_pkey PRIMARY KEY (id);


--
-- Name: financial_accounts financial_accounts_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.financial_accounts
    ADD CONSTRAINT financial_accounts_pkey PRIMARY KEY (id);


--
-- Name: financial_years financial_years_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.financial_years
    ADD CONSTRAINT financial_years_pkey PRIMARY KEY (id);


--
-- Name: financial_years financial_years_year_name_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.financial_years
    ADD CONSTRAINT financial_years_year_name_key UNIQUE (year_name);


--
-- Name: fine_rules fine_rules_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fine_rules
    ADD CONSTRAINT fine_rules_pkey PRIMARY KEY (id);


--
-- Name: gallery_images gallery_images_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.gallery_images
    ADD CONSTRAINT gallery_images_pkey PRIMARY KEY (id);


--
-- Name: grading_rules grading_rules_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.grading_rules
    ADD CONSTRAINT grading_rules_pkey PRIMARY KEY (id);


--
-- Name: grading_system grading_system_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.grading_system
    ADD CONSTRAINT grading_system_pkey PRIMARY KEY (id);


--
-- Name: income_heads income_heads_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.income_heads
    ADD CONSTRAINT income_heads_pkey PRIMARY KEY (id);


--
-- Name: inventory_categories inventory_categories_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_categories
    ADD CONSTRAINT inventory_categories_pkey PRIMARY KEY (id);


--
-- Name: inventory_issuance_items inventory_issuance_items_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_issuance_items
    ADD CONSTRAINT inventory_issuance_items_pkey PRIMARY KEY (id);


--
-- Name: inventory_issuances inventory_issuances_issue_no_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_issuances
    ADD CONSTRAINT inventory_issuances_issue_no_key UNIQUE (issue_no);


--
-- Name: inventory_issuances inventory_issuances_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_issuances
    ADD CONSTRAINT inventory_issuances_pkey PRIMARY KEY (id);


--
-- Name: inventory_items inventory_items_item_code_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_items
    ADD CONSTRAINT inventory_items_item_code_key UNIQUE (item_code);


--
-- Name: inventory_items inventory_items_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_items
    ADD CONSTRAINT inventory_items_pkey PRIMARY KEY (id);


--
-- Name: inventory_purchase_items inventory_purchase_items_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_purchase_items
    ADD CONSTRAINT inventory_purchase_items_pkey PRIMARY KEY (id);


--
-- Name: inventory_purchases inventory_purchases_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_purchases
    ADD CONSTRAINT inventory_purchases_pkey PRIMARY KEY (id);


--
-- Name: inventory_purchases inventory_purchases_purchase_no_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_purchases
    ADD CONSTRAINT inventory_purchases_purchase_no_key UNIQUE (purchase_no);


--
-- Name: inventory_sale_items inventory_sale_items_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_sale_items
    ADD CONSTRAINT inventory_sale_items_pkey PRIMARY KEY (id);


--
-- Name: inventory_sales inventory_sales_invoice_no_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_sales
    ADD CONSTRAINT inventory_sales_invoice_no_key UNIQUE (invoice_no);


--
-- Name: inventory_sales inventory_sales_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_sales
    ADD CONSTRAINT inventory_sales_pkey PRIMARY KEY (id);


--
-- Name: inventory_sales inventory_sales_sale_no_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_sales
    ADD CONSTRAINT inventory_sales_sale_no_key UNIQUE (sale_no);


--
-- Name: inventory_stock_movements inventory_stock_movements_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_stock_movements
    ADD CONSTRAINT inventory_stock_movements_pkey PRIMARY KEY (id);


--
-- Name: inventory_suppliers inventory_suppliers_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_suppliers
    ADD CONSTRAINT inventory_suppliers_pkey PRIMARY KEY (id);


--
-- Name: inventory_transactions inventory_transactions_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_transactions
    ADD CONSTRAINT inventory_transactions_pkey PRIMARY KEY (id);


--
-- Name: journal_entries journal_entries_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.journal_entries
    ADD CONSTRAINT journal_entries_pkey PRIMARY KEY (id);


--
-- Name: landing_committee landing_committee_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.landing_committee
    ADD CONSTRAINT landing_committee_pkey PRIMARY KEY (id);


--
-- Name: landing_settings landing_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.landing_settings
    ADD CONSTRAINT landing_settings_pkey PRIMARY KEY (id);


--
-- Name: leave_balances leave_balances_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.leave_balances
    ADD CONSTRAINT leave_balances_pkey PRIMARY KEY (id);


--
-- Name: leave_balances leave_balances_staff_id_category_name_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.leave_balances
    ADD CONSTRAINT leave_balances_staff_id_category_name_key UNIQUE (staff_id, category_name);


--
-- Name: leave_categories leave_categories_name_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.leave_categories
    ADD CONSTRAINT leave_categories_name_key UNIQUE (name);


--
-- Name: leave_categories leave_categories_name_unique; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.leave_categories
    ADD CONSTRAINT leave_categories_name_unique UNIQUE (name);


--
-- Name: leave_categories leave_categories_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.leave_categories
    ADD CONSTRAINT leave_categories_pkey PRIMARY KEY (id);


--
-- Name: leaves leaves_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.leaves
    ADD CONSTRAINT leaves_pkey PRIMARY KEY (id);


--
-- Name: migration_log migration_log_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.migration_log
    ADD CONSTRAINT migration_log_pkey PRIMARY KEY (id);


--
-- Name: notices notices_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.notices
    ADD CONSTRAINT notices_pkey PRIMARY KEY (id);


--
-- Name: notification_history notification_history_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.notification_history
    ADD CONSTRAINT notification_history_pkey PRIMARY KEY (id);


--
-- Name: notification_settings notification_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.notification_settings
    ADD CONSTRAINT notification_settings_pkey PRIMARY KEY (id);


--
-- Name: notifications notifications_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.notifications
    ADD CONSTRAINT notifications_pkey PRIMARY KEY (id);


--
-- Name: organizations organizations_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.organizations
    ADD CONSTRAINT organizations_pkey PRIMARY KEY (id);


--
-- Name: payment_allocations payment_allocations_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.payment_allocations
    ADD CONSTRAINT payment_allocations_pkey PRIMARY KEY (id);


--
-- Name: payment_refunds payment_refunds_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.payment_refunds
    ADD CONSTRAINT payment_refunds_pkey PRIMARY KEY (id);


--
-- Name: pending_admissions pending_admissions_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.pending_admissions
    ADD CONSTRAINT pending_admissions_pkey PRIMARY KEY (id);


--
-- Name: pending_admissions pending_admissions_reference_no_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.pending_admissions
    ADD CONSTRAINT pending_admissions_reference_no_key UNIQUE (reference_no);


--
-- Name: pending_auth_creation pending_auth_creation_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.pending_auth_creation
    ADD CONSTRAINT pending_auth_creation_pkey PRIMARY KEY (id);


--
-- Name: products products_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.products
    ADD CONSTRAINT products_pkey PRIMARY KEY (id);


--
-- Name: profiles profiles_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_pkey PRIMARY KEY (id);


--
-- Name: questions questions_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.questions
    ADD CONSTRAINT questions_pkey PRIMARY KEY (id);


--
-- Name: result_publish_log result_publish_log_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.result_publish_log
    ADD CONSTRAINT result_publish_log_pkey PRIMARY KEY (id);


--
-- Name: role_menu_permissions role_menu_permissions_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.role_menu_permissions
    ADD CONSTRAINT role_menu_permissions_pkey PRIMARY KEY (id);


--
-- Name: role_menu_permissions role_menu_permissions_role_menu_key_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.role_menu_permissions
    ADD CONSTRAINT role_menu_permissions_role_menu_key_key UNIQUE (role, menu_key);


--
-- Name: roles roles_name_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.roles
    ADD CONSTRAINT roles_name_key UNIQUE (name);


--
-- Name: roles roles_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.roles
    ADD CONSTRAINT roles_pkey PRIMARY KEY (id);


--
-- Name: salary_advances salary_advances_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.salary_advances
    ADD CONSTRAINT salary_advances_pkey PRIMARY KEY (id);


--
-- Name: salary_balances salary_balances_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.salary_balances
    ADD CONSTRAINT salary_balances_pkey PRIMARY KEY (id);


--
-- Name: salary_balances salary_balances_staff_id_month_year_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.salary_balances
    ADD CONSTRAINT salary_balances_staff_id_month_year_key UNIQUE (staff_id, month, year);


--
-- Name: salary_categories salary_categories_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.salary_categories
    ADD CONSTRAINT salary_categories_pkey PRIMARY KEY (id);


--
-- Name: salary_increments salary_increments_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.salary_increments
    ADD CONSTRAINT salary_increments_pkey PRIMARY KEY (id);


--
-- Name: salary_notifications salary_notifications_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.salary_notifications
    ADD CONSTRAINT salary_notifications_pkey PRIMARY KEY (id);


--
-- Name: salary_payments salary_payments_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.salary_payments
    ADD CONSTRAINT salary_payments_pkey PRIMARY KEY (id);


--
-- Name: salary_promotions salary_promotions_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.salary_promotions
    ADD CONSTRAINT salary_promotions_pkey PRIMARY KEY (id);


--
-- Name: salary_version_history salary_version_history_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.salary_version_history
    ADD CONSTRAINT salary_version_history_pkey PRIMARY KEY (id);


--
-- Name: scholarship_applications scholarship_applications_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.scholarship_applications
    ADD CONSTRAINT scholarship_applications_pkey PRIMARY KEY (id);


--
-- Name: school_features school_features_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.school_features
    ADD CONSTRAINT school_features_pkey PRIMARY KEY (id);


--
-- Name: school_settings school_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.school_settings
    ADD CONSTRAINT school_settings_pkey PRIMARY KEY (id);


--
-- Name: sections sections_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.sections
    ADD CONSTRAINT sections_pkey PRIMARY KEY (id);


--
-- Name: sibling_groups sibling_groups_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.sibling_groups
    ADD CONSTRAINT sibling_groups_pkey PRIMARY KEY (id);


--
-- Name: staff_attendance staff_attendance_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.staff_attendance
    ADD CONSTRAINT staff_attendance_pkey PRIMARY KEY (id);


--
-- Name: staff_attendance staff_attendance_staff_id_date_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.staff_attendance
    ADD CONSTRAINT staff_attendance_staff_id_date_key UNIQUE (staff_id, date);


--
-- Name: staff staff_employee_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.staff
    ADD CONSTRAINT staff_employee_id_key UNIQUE (employee_id);


--
-- Name: staff staff_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.staff
    ADD CONSTRAINT staff_pkey PRIMARY KEY (id);


--
-- Name: staff_salaries staff_salaries_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.staff_salaries
    ADD CONSTRAINT staff_salaries_pkey PRIMARY KEY (id);


--
-- Name: student_attendance student_attendance_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_attendance
    ADD CONSTRAINT student_attendance_pkey PRIMARY KEY (id);


--
-- Name: student_attendance student_attendance_student_id_date_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_attendance
    ADD CONSTRAINT student_attendance_student_id_date_key UNIQUE (student_id, date);


--
-- Name: student_enrollments student_enrollments_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_enrollments
    ADD CONSTRAINT student_enrollments_pkey PRIMARY KEY (id);


--
-- Name: student_enrollments student_enrollments_student_id_academic_year_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_enrollments
    ADD CONSTRAINT student_enrollments_student_id_academic_year_id_key UNIQUE (student_id, academic_year_id);


--
-- Name: student_fee_advance student_fee_advance_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_fee_advance
    ADD CONSTRAINT student_fee_advance_pkey PRIMARY KEY (id);


--
-- Name: student_fee_dues student_fee_dues_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_fee_dues
    ADD CONSTRAINT student_fee_dues_pkey PRIMARY KEY (id);


--
-- Name: student_fee_dues student_fee_dues_unique_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_fee_dues
    ADD CONSTRAINT student_fee_dues_unique_key UNIQUE (student_id, category_id, month, academic_year_id);


--
-- Name: student_leave_attachments student_leave_attachments_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_leave_attachments
    ADD CONSTRAINT student_leave_attachments_pkey PRIMARY KEY (id);


--
-- Name: student_leaves student_leaves_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_leaves
    ADD CONSTRAINT student_leaves_pkey PRIMARY KEY (id);


--
-- Name: student_marks_new student_marks_new_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_marks_new
    ADD CONSTRAINT student_marks_new_pkey PRIMARY KEY (id);


--
-- Name: student_marks_new student_marks_new_student_id_term_id_exam_subject_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_marks_new
    ADD CONSTRAINT student_marks_new_student_id_term_id_exam_subject_id_key UNIQUE (student_id, term_id, exam_subject_id);


--
-- Name: student_siblings student_siblings_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_siblings
    ADD CONSTRAINT student_siblings_pkey PRIMARY KEY (id);


--
-- Name: student_siblings student_siblings_student_id_sibling_group_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_siblings
    ADD CONSTRAINT student_siblings_student_id_sibling_group_id_key UNIQUE (student_id, sibling_group_id);


--
-- Name: students students_admission_no_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.students
    ADD CONSTRAINT students_admission_no_key UNIQUE (student_id);


--
-- Name: students students_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.students
    ADD CONSTRAINT students_pkey PRIMARY KEY (id);


--
-- Name: students students_qr_code_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.students
    ADD CONSTRAINT students_qr_code_key UNIQUE (qr_code);


--
-- Name: students students_rfid_uid_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.students
    ADD CONSTRAINT students_rfid_uid_key UNIQUE (rfid_uid);


--
-- Name: subjects subjects_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.subjects
    ADD CONSTRAINT subjects_pkey PRIMARY KEY (id);


--
-- Name: teacher_profiles teacher_profiles_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.teacher_profiles
    ADD CONSTRAINT teacher_profiles_pkey PRIMARY KEY (id);


--
-- Name: students unique_class_section_roll; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.students
    ADD CONSTRAINT unique_class_section_roll UNIQUE (class_id, section_id, class_roll);


--
-- Name: salary_payments unique_staff_month_year; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.salary_payments
    ADD CONSTRAINT unique_staff_month_year UNIQUE (staff_id, month, year);


--
-- Name: salary_balances unique_staff_monthly_salary; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.salary_balances
    ADD CONSTRAINT unique_staff_monthly_salary UNIQUE (staff_id, year, month);


--
-- Name: fee_transactions unique_student_category_month; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_transactions
    ADD CONSTRAINT unique_student_category_month UNIQUE (student_id, category_id, month);


--
-- Name: student_fee_dues unique_student_category_month_year; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_fee_dues
    ADD CONSTRAINT unique_student_category_month_year UNIQUE (student_id, category_id, month, academic_year_id);


--
-- Name: students unique_student_identity; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.students
    ADD CONSTRAINT unique_student_identity UNIQUE (name, father_name, mother_name);


--
-- Name: academic_years unique_year_name; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.academic_years
    ADD CONSTRAINT unique_year_name UNIQUE (year_name);


--
-- Name: vouchers vouchers_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.vouchers
    ADD CONSTRAINT vouchers_pkey PRIMARY KEY (id);


--
-- Name: vouchers vouchers_voucher_no_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.vouchers
    ADD CONSTRAINT vouchers_voucher_no_key UNIQUE (voucher_no);


--
-- Name: year_rollover_log year_rollover_log_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.year_rollover_log
    ADD CONSTRAINT year_rollover_log_pkey PRIMARY KEY (id);


--
-- Name: idx_account_credentials_created; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_account_credentials_created ON public.account_credentials USING btree (created_at DESC);


--
-- Name: idx_account_credentials_email; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_account_credentials_email ON public.account_credentials USING btree (email);


--
-- Name: idx_account_credentials_entity; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_account_credentials_entity ON public.account_credentials USING btree (entity_type, entity_id);


--
-- Name: idx_advance_payments_student; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_advance_payments_student ON public.advance_payments USING btree (student_id);


--
-- Name: idx_attendance_date; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_attendance_date ON public.student_attendance USING btree (date);


--
-- Name: idx_attendance_holidays_date; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_attendance_holidays_date ON public.attendance_holidays USING btree (holiday_date);


--
-- Name: idx_attendance_student_date; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_attendance_student_date ON public.student_attendance USING btree (student_id, date);


--
-- Name: idx_audit_logs_entity; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_audit_logs_entity ON public.audit_logs USING btree (entity_type, entity_id);


--
-- Name: idx_compiled_results_published; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_compiled_results_published ON public.compiled_results USING btree (is_published);


--
-- Name: idx_compiled_results_rank; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_compiled_results_rank ON public.compiled_results USING btree (class_rank);


--
-- Name: idx_compiled_results_status; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_compiled_results_status ON public.compiled_results USING btree (result_status);


--
-- Name: idx_compiled_results_student; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_compiled_results_student ON public.compiled_results USING btree (student_id);


--
-- Name: idx_compiled_results_term; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_compiled_results_term ON public.compiled_results USING btree (term_id);


--
-- Name: idx_enrollments_class; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_enrollments_class ON public.student_enrollments USING btree (class_id, academic_year_id);


--
-- Name: idx_enrollments_student; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_enrollments_student ON public.student_enrollments USING btree (student_id);


--
-- Name: idx_enrollments_year; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_enrollments_year ON public.student_enrollments USING btree (academic_year_id);


--
-- Name: idx_exam_subjects_class; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_exam_subjects_class ON public.exam_subjects USING btree (class_id);


--
-- Name: idx_exam_subjects_section; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_exam_subjects_section ON public.exam_subjects USING btree (section_id);


--
-- Name: idx_exam_subjects_term; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_exam_subjects_term ON public.exam_subjects USING btree (term_id);


--
-- Name: idx_exam_terms_academic_year; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_exam_terms_academic_year ON public.exam_terms USING btree (academic_year_id);


--
-- Name: idx_exam_terms_result_status; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_exam_terms_result_status ON public.exam_terms USING btree (result_status);


--
-- Name: idx_exam_terms_status; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_exam_terms_status ON public.exam_terms USING btree (status);


--
-- Name: idx_fee_assignment_history_action; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_assignment_history_action ON public.fee_assignment_history USING btree (action);


--
-- Name: idx_fee_assignment_history_assignment; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_assignment_history_assignment ON public.fee_assignment_history USING btree (assignment_id);


--
-- Name: idx_fee_assignment_history_student; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_assignment_history_student ON public.fee_assignment_history USING btree (student_id);


--
-- Name: idx_fee_categories_academic_year; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_categories_academic_year ON public.fee_categories USING btree (academic_year_id);


--
-- Name: idx_fee_categories_custom; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_categories_custom ON public.fee_categories USING gin (custom_schedule);


--
-- Name: idx_fee_categories_frequency; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_categories_frequency ON public.fee_categories USING btree (frequency);


--
-- Name: idx_fee_invoices_academic_year; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_invoices_academic_year ON public.fee_invoices USING btree (academic_year_id);


--
-- Name: idx_fee_invoices_carry_unique; Type: INDEX; Schema: public; Owner: postgres
--

CREATE UNIQUE INDEX idx_fee_invoices_carry_unique ON public.fee_invoices USING btree (source_invoice_id) WHERE ((is_carry_forward = true) AND (source_invoice_id IS NOT NULL));


--
-- Name: idx_fee_invoices_due_date; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_invoices_due_date ON public.fee_invoices USING btree (due_date);


--
-- Name: idx_fee_invoices_status; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_invoices_status ON public.fee_invoices USING btree (status);


--
-- Name: idx_fee_invoices_student; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_invoices_student ON public.fee_invoices USING btree (student_id);


--
-- Name: idx_fee_payments_fee_transaction_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_payments_fee_transaction_id ON public.fee_payments USING btree (fee_transaction_id);


--
-- Name: idx_fee_payments_payment_date; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_payments_payment_date ON public.fee_payments USING btree (payment_date);


--
-- Name: idx_fee_payments_receipt_no; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_payments_receipt_no ON public.fee_payments USING btree (receipt_no);


--
-- Name: idx_fee_payments_student_date; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_payments_student_date ON public.fee_payments USING btree (student_id, payment_date DESC);


--
-- Name: idx_fee_payments_student_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_payments_student_id ON public.fee_payments USING btree (student_id);


--
-- Name: idx_fee_status; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_status ON public.fee_transactions USING btree (status);


--
-- Name: idx_fee_structure_items_category; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_structure_items_category ON public.fee_structure_items USING btree (category_id);


--
-- Name: idx_fee_structure_items_structure; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_structure_items_structure ON public.fee_structure_items USING btree (fee_structure_id);


--
-- Name: idx_fee_structure_items_structure_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_structure_items_structure_id ON public.fee_structure_items USING btree (fee_structure_id);


--
-- Name: idx_fee_structure_versions_structure; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_structure_versions_structure ON public.fee_structure_versions USING btree (structure_id);


--
-- Name: idx_fee_structures_academic_year; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_structures_academic_year ON public.fee_structures USING btree (academic_year_id);


--
-- Name: idx_fee_structures_active; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_structures_active ON public.fee_structures USING btree (is_active);


--
-- Name: idx_fee_structures_class; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_structures_class ON public.fee_structures USING btree (class_id);


--
-- Name: idx_fee_student_assignments_academic_year; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_student_assignments_academic_year ON public.fee_student_assignments USING btree (academic_year_id);


--
-- Name: idx_fee_student_assignments_active; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_student_assignments_active ON public.fee_student_assignments USING btree (is_active) WHERE (is_active = true);


--
-- Name: idx_fee_student_assignments_effective_dates; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_student_assignments_effective_dates ON public.fee_student_assignments USING btree (effective_from, effective_to);


--
-- Name: idx_fee_student_assignments_structure; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_student_assignments_structure ON public.fee_student_assignments USING btree (fee_structure_id);


--
-- Name: idx_fee_student_assignments_student; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_student_assignments_student ON public.fee_student_assignments USING btree (student_id);


--
-- Name: idx_fee_student_assignments_unique_active; Type: INDEX; Schema: public; Owner: postgres
--

CREATE UNIQUE INDEX idx_fee_student_assignments_unique_active ON public.fee_student_assignments USING btree (student_id, academic_year_id) WHERE (is_active = true);


--
-- Name: idx_fee_transactions_discount_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_transactions_discount_id ON public.fee_transactions USING btree (discount_id);


--
-- Name: idx_fee_transactions_due_amount; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_transactions_due_amount ON public.fee_transactions USING btree (due_amount) WHERE (due_amount > (0)::numeric);


--
-- Name: idx_fee_transactions_due_date; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_transactions_due_date ON public.fee_transactions USING btree (due_date) WHERE ((status)::text = ANY ((ARRAY['pending'::character varying, 'partial'::character varying])::text[]));


--
-- Name: idx_fee_transactions_fee_structure; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_transactions_fee_structure ON public.fee_transactions USING btree (fee_structure_id);


--
-- Name: idx_fee_transactions_fine_rule_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_transactions_fine_rule_id ON public.fee_transactions USING btree (fine_rule_id);


--
-- Name: idx_fee_transactions_month; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_transactions_month ON public.fee_transactions USING btree (month);


--
-- Name: idx_fee_transactions_receipt; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_transactions_receipt ON public.fee_transactions USING btree (receipt_no);


--
-- Name: idx_fee_transactions_status; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_transactions_status ON public.fee_transactions USING btree (status);


--
-- Name: idx_fee_transactions_student; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_transactions_student ON public.fee_transactions USING btree (student_id);


--
-- Name: idx_fee_transactions_student_month; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_transactions_student_month ON public.fee_transactions USING btree (student_id, month);


--
-- Name: idx_fee_transactions_student_status; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_fee_transactions_student_status ON public.fee_transactions USING btree (student_id, status) WHERE ((status)::text <> 'cancelled'::text);


--
-- Name: idx_finance_salary_reference_unique; Type: INDEX; Schema: public; Owner: postgres
--

CREATE UNIQUE INDEX idx_finance_salary_reference_unique ON public.finance_transactions USING btree (reference_id) WHERE (((source_type)::text = ANY ((ARRAY['salary_payment'::character varying, 'salary'::character varying])::text[])) AND (reference_id IS NOT NULL));


--
-- Name: idx_finance_transactions_date; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_finance_transactions_date ON public.finance_transactions USING btree (date);


--
-- Name: idx_finance_transactions_fee_payment_unique; Type: INDEX; Schema: public; Owner: postgres
--

CREATE UNIQUE INDEX idx_finance_transactions_fee_payment_unique ON public.finance_transactions USING btree (source_type, source_id) WHERE (((source_type)::text = 'fee_payment'::text) AND (source_id IS NOT NULL));


--
-- Name: idx_finance_transactions_source; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_finance_transactions_source ON public.finance_transactions USING btree (source_type, source_id);


--
-- Name: idx_finance_transactions_type; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_finance_transactions_type ON public.finance_transactions USING btree (type);


--
-- Name: idx_finance_transactions_type_date; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_finance_transactions_type_date ON public.finance_transactions USING btree (type, date);


--
-- Name: idx_financial_accounts_name; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_financial_accounts_name ON public.financial_accounts USING btree (account_name);


--
-- Name: idx_grading_rules_academic_year; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_grading_rules_academic_year ON public.grading_rules USING btree (academic_year_id);


--
-- Name: idx_invoice_items_invoice; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_invoice_items_invoice ON public.fee_invoice_items USING btree (invoice_id);


--
-- Name: idx_journal_entries_account_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_journal_entries_account_id ON public.journal_entries USING btree (account_id);


--
-- Name: idx_journal_entries_voucher_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_journal_entries_voucher_id ON public.journal_entries USING btree (voucher_id);


--
-- Name: idx_leaves_staff_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_leaves_staff_id ON public.leaves USING btree (staff_id);


--
-- Name: idx_payment_allocations_category; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_payment_allocations_category ON public.payment_allocations USING btree (category_id);


--
-- Name: idx_payment_allocations_payment; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_payment_allocations_payment ON public.payment_allocations USING btree (payment_id);


--
-- Name: idx_payment_refunds_payment; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_payment_refunds_payment ON public.payment_refunds USING btree (payment_id);


--
-- Name: idx_pending_admissions_applied; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_pending_admissions_applied ON public.pending_admissions USING btree (applied_at DESC);


--
-- Name: idx_pending_admissions_class; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_pending_admissions_class ON public.pending_admissions USING btree (class_id);


--
-- Name: idx_pending_admissions_ref; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_pending_admissions_ref ON public.pending_admissions USING btree (reference_no);


--
-- Name: idx_pending_admissions_status; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_pending_admissions_status ON public.pending_admissions USING btree (status);


--
-- Name: idx_pending_auth_entity_unique; Type: INDEX; Schema: public; Owner: postgres
--

CREATE UNIQUE INDEX idx_pending_auth_entity_unique ON public.pending_auth_creation USING btree (entity_type, entity_id) WHERE (status = ANY (ARRAY['pending'::text, 'processing'::text]));


--
-- Name: idx_pending_auth_status; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_pending_auth_status ON public.pending_auth_creation USING btree (status) WHERE (status = 'pending'::text);


--
-- Name: idx_rollover_source; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_rollover_source ON public.year_rollover_log USING btree (source_year_id);


--
-- Name: idx_rollover_target; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_rollover_target ON public.year_rollover_log USING btree (target_year_id);


--
-- Name: idx_salary_advances_staff_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_salary_advances_staff_id ON public.salary_advances USING btree (staff_id);


--
-- Name: idx_salary_balances_staff_date; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_salary_balances_staff_date ON public.salary_balances USING btree (staff_id, year, month);


--
-- Name: idx_salary_balances_staff_month_year; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_salary_balances_staff_month_year ON public.salary_balances USING btree (staff_id, month, year);


--
-- Name: idx_salary_increments_staff_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_salary_increments_staff_id ON public.salary_increments USING btree (staff_id);


--
-- Name: idx_salary_notifications_staff_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_salary_notifications_staff_id ON public.salary_notifications USING btree (staff_id);


--
-- Name: idx_salary_payments_staff_month_year; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_salary_payments_staff_month_year ON public.salary_payments USING btree (staff_id, month, year);


--
-- Name: idx_salary_payments_staff_period; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_salary_payments_staff_period ON public.salary_payments USING btree (staff_id, year, month);


--
-- Name: idx_salary_promotions_staff_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_salary_promotions_staff_id ON public.salary_promotions USING btree (staff_id);


--
-- Name: idx_scholarship_student; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_scholarship_student ON public.scholarship_applications USING btree (student_id);


--
-- Name: idx_sections_class_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_sections_class_id ON public.sections USING btree (class_id);


--
-- Name: idx_staff_attendance_year; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_staff_attendance_year ON public.staff_attendance USING btree (academic_year_id);


--
-- Name: idx_staff_organization; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_staff_organization ON public.staff USING btree (organization_id);


--
-- Name: idx_staff_salaries_category_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_staff_salaries_category_id ON public.staff_salaries USING btree (salary_category_id);


--
-- Name: idx_staff_salaries_current; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_staff_salaries_current ON public.staff_salaries USING btree (staff_id, is_current);


--
-- Name: idx_staff_salaries_effective; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_staff_salaries_effective ON public.staff_salaries USING btree (effective_from, effective_to);


--
-- Name: idx_staff_salaries_staff_current; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_staff_salaries_staff_current ON public.staff_salaries USING btree (staff_id, is_current);


--
-- Name: idx_staff_salaries_staff_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_staff_salaries_staff_id ON public.staff_salaries USING btree (staff_id);


--
-- Name: idx_stock_movements_date; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_stock_movements_date ON public.inventory_stock_movements USING btree (movement_date);


--
-- Name: idx_stock_movements_item; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_stock_movements_item ON public.inventory_stock_movements USING btree (item_id);


--
-- Name: idx_stock_movements_year; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_stock_movements_year ON public.inventory_stock_movements USING btree (academic_year_id);


--
-- Name: idx_student_attendance_date; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_student_attendance_date ON public.student_attendance USING btree (date);


--
-- Name: idx_student_attendance_student_date; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_student_attendance_student_date ON public.student_attendance USING btree (student_id, date);


--
-- Name: idx_student_attendance_year; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_student_attendance_year ON public.student_attendance USING btree (academic_year_id);


--
-- Name: idx_student_class; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_student_class ON public.students USING btree (class_id);


--
-- Name: idx_student_fee_advance_category; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_student_fee_advance_category ON public.student_fee_advance USING btree (category_id);


--
-- Name: idx_student_fee_advance_status; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_student_fee_advance_status ON public.student_fee_advance USING btree (status);


--
-- Name: idx_student_fee_advance_student; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_student_fee_advance_student ON public.student_fee_advance USING btree (student_id);


--
-- Name: idx_student_fee_dues_academic_year; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_student_fee_dues_academic_year ON public.student_fee_dues USING btree (academic_year_id);


--
-- Name: idx_student_fee_dues_due_date; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_student_fee_dues_due_date ON public.student_fee_dues USING btree (due_date);


--
-- Name: idx_student_fee_dues_month; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_student_fee_dues_month ON public.student_fee_dues USING btree (month);


--
-- Name: idx_student_fee_dues_status; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_student_fee_dues_status ON public.student_fee_dues USING btree (status);


--
-- Name: idx_student_fee_dues_student; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_student_fee_dues_student ON public.student_fee_dues USING btree (student_id);


--
-- Name: idx_student_marks_status; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_student_marks_status ON public.student_marks_new USING btree (entry_status);


--
-- Name: idx_student_marks_student; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_student_marks_student ON public.student_marks_new USING btree (student_id);


--
-- Name: idx_student_marks_subject; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_student_marks_subject ON public.student_marks_new USING btree (exam_subject_id);


--
-- Name: idx_student_marks_term; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_student_marks_term ON public.student_marks_new USING btree (term_id);


--
-- Name: idx_student_marks_term_status; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_student_marks_term_status ON public.student_marks_new USING btree (term_id, entry_status);


--
-- Name: idx_student_search; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_student_search ON public.students USING btree (name, student_id);


--
-- Name: idx_students_class; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_students_class ON public.students USING btree (class_id);


--
-- Name: idx_students_class_section; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_students_class_section ON public.students USING btree (class_id, section_id) WHERE ((status)::text = 'active'::text);


--
-- Name: idx_students_current_fee_structure; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_students_current_fee_structure ON public.students USING btree (current_fee_structure_id);


--
-- Name: idx_students_name; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_students_name ON public.students USING btree (name);


--
-- Name: idx_students_organization; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_students_organization ON public.students USING btree (organization_id);


--
-- Name: idx_students_qr; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_students_qr ON public.students USING btree (qr_code);


--
-- Name: idx_students_rfid; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_students_rfid ON public.students USING btree (rfid_uid);


--
-- Name: idx_students_section; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_students_section ON public.students USING btree (section_id);


--
-- Name: idx_students_section_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_students_section_id ON public.students USING btree (section_id);


--
-- Name: idx_students_status; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_students_status ON public.students USING btree (status);


--
-- Name: idx_students_status_class; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_students_status_class ON public.students USING btree (status, class_id);


--
-- Name: idx_students_student_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_students_student_id ON public.students USING btree (student_id);


--
-- Name: idx_unique_current_salary; Type: INDEX; Schema: public; Owner: postgres
--

CREATE UNIQUE INDEX idx_unique_current_salary ON public.staff_salaries USING btree (staff_id) WHERE (is_current = true);


--
-- Name: idx_unique_holiday_date; Type: INDEX; Schema: public; Owner: postgres
--

CREATE UNIQUE INDEX idx_unique_holiday_date ON public.attendance_holidays USING btree (holiday_date);


--
-- Name: unique_student_leave_date_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE UNIQUE INDEX unique_student_leave_date_idx ON public.student_leaves USING btree (student_id, start_date, end_date);


--
-- Name: fee_student_assignments auto_update_student_fee_structure_trigger; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER auto_update_student_fee_structure_trigger AFTER INSERT OR UPDATE ON public.fee_student_assignments FOR EACH ROW WHEN ((new.is_active = true)) EXECUTE FUNCTION public.auto_update_student_fee_structure();


--
-- Name: fee_student_assignments log_fee_assignment_changes_trigger; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER log_fee_assignment_changes_trigger AFTER INSERT OR DELETE OR UPDATE ON public.fee_student_assignments FOR EACH ROW EXECUTE FUNCTION public.log_fee_assignment_changes();


--
-- Name: staff_salaries salary_version_history_trigger; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER salary_version_history_trigger AFTER UPDATE ON public.staff_salaries FOR EACH ROW EXECUTE FUNCTION public.log_salary_version_history();


--
-- Name: students trg_auto_assign_fee_structure; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_auto_assign_fee_structure AFTER INSERT ON public.students FOR EACH ROW EXECUTE FUNCTION public.auto_assign_fee_structure_to_new_student();


--
-- Name: students trg_auto_assign_on_new_student; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_auto_assign_on_new_student AFTER INSERT ON public.students FOR EACH ROW EXECUTE FUNCTION public.trg_auto_assign_on_new_student();


--
-- Name: fee_student_assignments trg_auto_reassign_on_assignment_delete; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_auto_reassign_on_assignment_delete AFTER DELETE ON public.fee_student_assignments FOR EACH ROW EXECUTE FUNCTION public.trg_auto_reassign_on_assignment_delete();


--
-- Name: students trg_auto_reassign_on_class_change; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_auto_reassign_on_class_change AFTER UPDATE OF class_id ON public.students FOR EACH ROW EXECUTE FUNCTION public.trg_auto_reassign_on_class_change();


--
-- Name: fee_structures trg_cleanup_on_structure_delete; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_cleanup_on_structure_delete BEFORE DELETE ON public.fee_structures FOR EACH ROW EXECUTE FUNCTION public.cleanup_dues_on_structure_delete();


--
-- Name: fee_structures trg_cleanup_on_structure_update; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_cleanup_on_structure_update BEFORE UPDATE ON public.fee_structures FOR EACH ROW EXECUTE FUNCTION public.cleanup_dues_on_structure_update();


--
-- Name: fee_student_assignments trg_generate_dues_on_assignment; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_generate_dues_on_assignment AFTER INSERT ON public.fee_student_assignments FOR EACH ROW WHEN ((new.is_active = true)) EXECUTE FUNCTION public.auto_generate_dues_on_assignment();


--
-- Name: students trg_generate_one_time_fees; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_generate_one_time_fees AFTER INSERT ON public.students FOR EACH ROW EXECUTE FUNCTION public.generate_one_time_fees_on_admission();


--
-- Name: staff_salaries trg_handle_current_staff_salary; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_handle_current_staff_salary BEFORE INSERT OR UPDATE ON public.staff_salaries FOR EACH ROW EXECUTE FUNCTION public.handle_current_staff_salary();


--
-- Name: landing_settings trg_landing_settings_updated_at; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_landing_settings_updated_at BEFORE UPDATE ON public.landing_settings FOR EACH ROW EXECUTE FUNCTION public.tg_landing_settings_updated_at();


--
-- Name: profiles trg_prevent_role_escalation; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_prevent_role_escalation BEFORE UPDATE ON public.profiles FOR EACH ROW EXECUTE FUNCTION public.prevent_role_escalation();


--
-- Name: staff trg_queue_staff_auth; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_queue_staff_auth AFTER INSERT ON public.staff FOR EACH ROW EXECUTE FUNCTION public.queue_staff_auth_creation();


--
-- Name: students trg_queue_student_auth; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_queue_student_auth AFTER INSERT ON public.students FOR EACH ROW EXECUTE FUNCTION public.queue_student_auth_creation();


--
-- Name: finance_transactions trg_recalc_acct_balance; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_recalc_acct_balance AFTER INSERT OR DELETE OR UPDATE ON public.finance_transactions FOR EACH ROW EXECUTE FUNCTION public.trg_recalc_account_balance();


--
-- Name: journal_entries trg_recalc_from_journal; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_recalc_from_journal AFTER INSERT OR DELETE OR UPDATE ON public.journal_entries FOR EACH ROW EXECUTE FUNCTION public.trg_recalc_from_journal();


--
-- Name: fee_student_assignments trg_set_academic_year_dates; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_set_academic_year_dates BEFORE INSERT OR UPDATE OF academic_year_id, effective_from, effective_to ON public.fee_student_assignments FOR EACH ROW EXECUTE FUNCTION public.set_academic_year_dates();


--
-- Name: students trg_sync_enrollment_on_admission; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_sync_enrollment_on_admission AFTER INSERT ON public.students FOR EACH ROW EXECUTE FUNCTION public.trg_sync_enrollment_on_admission();


--
-- Name: students trg_sync_enrollment_on_class_change; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_sync_enrollment_on_class_change AFTER UPDATE OF class_id, section_id, academic_year_id ON public.students FOR EACH ROW EXECUTE FUNCTION public.trg_sync_enrollment_on_class_change();


--
-- Name: fee_payments trg_sync_fee_payment_to_finance; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_sync_fee_payment_to_finance AFTER INSERT OR DELETE OR UPDATE ON public.fee_payments FOR EACH ROW EXECUTE FUNCTION public.sync_fee_payment_to_finance();


--
-- Name: inventory_purchases trg_sync_inventory_purchase_to_finance; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_sync_inventory_purchase_to_finance AFTER INSERT OR DELETE OR UPDATE ON public.inventory_purchases FOR EACH ROW EXECUTE FUNCTION public.sync_inventory_purchase_to_finance();


--
-- Name: inventory_sales trg_sync_inventory_sale_to_finance; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_sync_inventory_sale_to_finance AFTER INSERT OR DELETE OR UPDATE ON public.inventory_sales FOR EACH ROW EXECUTE FUNCTION public.sync_inventory_sale_to_finance();


--
-- Name: salary_payments trg_sync_salary_payment; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_sync_salary_payment AFTER INSERT OR DELETE OR UPDATE ON public.salary_payments FOR EACH ROW EXECUTE FUNCTION public.sync_salary_payment_to_finance();


--
-- Name: fee_structures trg_sync_students_on_fee_structure; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_sync_students_on_fee_structure AFTER INSERT OR UPDATE ON public.fee_structures FOR EACH ROW EXECUTE FUNCTION public.sync_students_on_fee_structure_change();


--
-- Name: salary_payments trg_update_salary_balance; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_update_salary_balance AFTER INSERT OR DELETE OR UPDATE ON public.salary_payments FOR EACH ROW EXECUTE FUNCTION public.update_salary_balance_on_payment();


--
-- Name: student_leaves trigger_auto_mark_leave; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trigger_auto_mark_leave AFTER UPDATE ON public.student_leaves FOR EACH ROW EXECUTE FUNCTION public.auto_mark_student_leave_attendance();


--
-- Name: leaves trigger_auto_update_staff_status; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trigger_auto_update_staff_status AFTER UPDATE ON public.leaves FOR EACH ROW EXECUTE FUNCTION public.auto_update_staff_status_on_leave();


--
-- Name: staff trigger_create_leave_balance; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trigger_create_leave_balance AFTER INSERT ON public.staff FOR EACH ROW EXECUTE FUNCTION public.create_leave_balance_on_staff_create();


--
-- Name: fee_transactions trigger_due_changes_transactions; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trigger_due_changes_transactions AFTER UPDATE ON public.fee_transactions FOR EACH ROW WHEN ((old.due_amount <> new.due_amount)) EXECUTE FUNCTION public.notify_due_changes();


--
-- Name: fee_payments trigger_process_fee_payment; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trigger_process_fee_payment AFTER INSERT ON public.fee_payments FOR EACH ROW EXECUTE FUNCTION public.trigger_process_fee_payment();


--
-- Name: student_leaves trigger_sync_attendance_on_leave_date_correction; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trigger_sync_attendance_on_leave_date_correction AFTER UPDATE OF end_date ON public.student_leaves FOR EACH ROW EXECUTE FUNCTION public.sync_attendance_on_leave_date_correction();


--
-- Name: leaves trigger_update_leave_balance; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trigger_update_leave_balance AFTER UPDATE ON public.leaves FOR EACH ROW EXECUTE FUNCTION public.update_leave_balance_on_approval();


--
-- Name: fee_payments trigger_update_payment_allocations; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trigger_update_payment_allocations AFTER UPDATE ON public.fee_payments FOR EACH ROW EXECUTE FUNCTION public.trigger_update_payment_allocations();


--
-- Name: salary_promotions trigger_update_staff_on_promotion; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trigger_update_staff_on_promotion AFTER INSERT ON public.salary_promotions FOR EACH ROW EXECUTE FUNCTION public.update_staff_on_promotion();


--
-- Name: leaves trigger_update_staff_status_on_leave; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trigger_update_staff_status_on_leave AFTER UPDATE OF status ON public.leaves FOR EACH ROW EXECUTE FUNCTION public.update_staff_status_on_leave();


--
-- Name: leaves trigger_update_staff_status_on_leave_insert; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trigger_update_staff_status_on_leave_insert AFTER INSERT ON public.leaves FOR EACH ROW EXECUTE FUNCTION public.update_staff_status_on_leave();


--
-- Name: certificate_templates update_certificate_templates_updated_at; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER update_certificate_templates_updated_at BEFORE UPDATE ON public.certificate_templates FOR EACH ROW EXECUTE FUNCTION public.update_certificate_templates_updated_at();


--
-- Name: fee_student_assignments update_fee_student_assignments_updated_at; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER update_fee_student_assignments_updated_at BEFORE UPDATE ON public.fee_student_assignments FOR EACH ROW EXECUTE FUNCTION public.update_fee_assignment_updated_at();


--
-- Name: leaves update_leaves_updated_at; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER update_leaves_updated_at BEFORE UPDATE ON public.leaves FOR EACH ROW EXECUTE FUNCTION public.update_updated_at_column();


--
-- Name: pending_admissions update_pending_admissions_updated_at; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER update_pending_admissions_updated_at BEFORE UPDATE ON public.pending_admissions FOR EACH ROW EXECUTE FUNCTION public.update_updated_at_column();


--
-- Name: student_marks_new validate_mark_status; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER validate_mark_status BEFORE UPDATE ON public.student_marks_new FOR EACH ROW EXECUTE FUNCTION public.validate_mark_status_transition();


--
-- Name: account_credentials account_credentials_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.account_credentials
    ADD CONSTRAINT account_credentials_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: advance_installments advance_installments_advance_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.advance_installments
    ADD CONSTRAINT advance_installments_advance_id_fkey FOREIGN KEY (advance_id) REFERENCES public.salary_advances(id) ON DELETE CASCADE;


--
-- Name: advance_payments advance_payments_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.advance_payments
    ADD CONSTRAINT advance_payments_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.students(id);


--
-- Name: audit_logs audit_logs_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.audit_logs
    ADD CONSTRAINT audit_logs_created_by_fkey FOREIGN KEY (created_by) REFERENCES auth.users(id);


--
-- Name: chart_of_accounts chart_of_accounts_parent_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.chart_of_accounts
    ADD CONSTRAINT chart_of_accounts_parent_id_fkey FOREIGN KEY (parent_id) REFERENCES public.chart_of_accounts(id) ON DELETE SET NULL;


--
-- Name: classes classes_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.classes
    ADD CONSTRAINT classes_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.organizations(id) ON DELETE CASCADE;


--
-- Name: compiled_results compiled_results_academic_year_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.compiled_results
    ADD CONSTRAINT compiled_results_academic_year_id_fkey FOREIGN KEY (academic_year_id) REFERENCES public.academic_years(id);


--
-- Name: compiled_results compiled_results_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.compiled_results
    ADD CONSTRAINT compiled_results_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.students(id) ON DELETE CASCADE;


--
-- Name: compiled_results compiled_results_term_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.compiled_results
    ADD CONSTRAINT compiled_results_term_id_fkey FOREIGN KEY (term_id) REFERENCES public.exam_terms(id) ON DELETE CASCADE;


--
-- Name: exam_settings_new exam_settings_new_academic_year_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.exam_settings_new
    ADD CONSTRAINT exam_settings_new_academic_year_id_fkey FOREIGN KEY (academic_year_id) REFERENCES public.academic_years(id) ON DELETE CASCADE;


--
-- Name: exam_settings_new exam_settings_new_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.exam_settings_new
    ADD CONSTRAINT exam_settings_new_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES auth.users(id);


--
-- Name: exam_subjects exam_subjects_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.exam_subjects
    ADD CONSTRAINT exam_subjects_class_id_fkey FOREIGN KEY (class_id) REFERENCES public.classes(id) ON DELETE CASCADE;


--
-- Name: exam_subjects exam_subjects_section_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.exam_subjects
    ADD CONSTRAINT exam_subjects_section_id_fkey FOREIGN KEY (section_id) REFERENCES public.sections(id);


--
-- Name: exam_subjects exam_subjects_subject_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.exam_subjects
    ADD CONSTRAINT exam_subjects_subject_id_fkey FOREIGN KEY (subject_id) REFERENCES public.subjects(id);


--
-- Name: exam_subjects exam_subjects_term_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.exam_subjects
    ADD CONSTRAINT exam_subjects_term_id_fkey FOREIGN KEY (term_id) REFERENCES public.exam_terms(id) ON DELETE CASCADE;


--
-- Name: exam_terms exam_terms_academic_year_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.exam_terms
    ADD CONSTRAINT exam_terms_academic_year_id_fkey FOREIGN KEY (academic_year_id) REFERENCES public.academic_years(id) ON DELETE CASCADE;


--
-- Name: expense_heads expense_heads_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.expense_heads
    ADD CONSTRAINT expense_heads_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.organizations(id) ON DELETE CASCADE;


--
-- Name: fee_assignment_history fee_assignment_history_assignment_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_assignment_history
    ADD CONSTRAINT fee_assignment_history_assignment_fkey FOREIGN KEY (assignment_id) REFERENCES public.fee_student_assignments(id) ON DELETE SET NULL;


--
-- Name: fee_assignment_history fee_assignment_history_changed_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_assignment_history
    ADD CONSTRAINT fee_assignment_history_changed_by_fkey FOREIGN KEY (changed_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: fee_assignment_history fee_assignment_history_student_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_assignment_history
    ADD CONSTRAINT fee_assignment_history_student_fkey FOREIGN KEY (student_id) REFERENCES public.students(id) ON DELETE CASCADE;


--
-- Name: fee_categories fee_categories_academic_year_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_categories
    ADD CONSTRAINT fee_categories_academic_year_id_fkey FOREIGN KEY (academic_year_id) REFERENCES public.academic_years(id) ON DELETE CASCADE;


--
-- Name: fee_categories fee_categories_fine_rule_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_categories
    ADD CONSTRAINT fee_categories_fine_rule_id_fkey FOREIGN KEY (fine_rule_id) REFERENCES public.fine_rules(id);


--
-- Name: fee_discounts fee_discounts_scope_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_discounts
    ADD CONSTRAINT fee_discounts_scope_class_id_fkey FOREIGN KEY (scope_class_id) REFERENCES public.classes(id);


--
-- Name: fee_discounts fee_discounts_scope_section_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_discounts
    ADD CONSTRAINT fee_discounts_scope_section_id_fkey FOREIGN KEY (scope_section_id) REFERENCES public.sections(id);


--
-- Name: fee_invoice_items fee_invoice_items_category_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_invoice_items
    ADD CONSTRAINT fee_invoice_items_category_id_fkey FOREIGN KEY (category_id) REFERENCES public.fee_categories(id);


--
-- Name: fee_invoice_items fee_invoice_items_invoice_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_invoice_items
    ADD CONSTRAINT fee_invoice_items_invoice_id_fkey FOREIGN KEY (invoice_id) REFERENCES public.fee_invoices(id) ON DELETE CASCADE;


--
-- Name: fee_invoices fee_invoices_source_invoice_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_invoices
    ADD CONSTRAINT fee_invoices_source_invoice_id_fkey FOREIGN KEY (source_invoice_id) REFERENCES public.fee_invoices(id);


--
-- Name: fee_invoices fee_invoices_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_invoices
    ADD CONSTRAINT fee_invoices_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.students(id) ON DELETE CASCADE;


--
-- Name: fee_payments fee_payments_fee_transaction_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_payments
    ADD CONSTRAINT fee_payments_fee_transaction_id_fkey FOREIGN KEY (fee_transaction_id) REFERENCES public.fee_transactions(id) ON DELETE CASCADE;


--
-- Name: fee_payments fee_payments_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_payments
    ADD CONSTRAINT fee_payments_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.students(id) ON DELETE CASCADE;


--
-- Name: fee_structure_items fee_structure_items_fee_structure_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_structure_items
    ADD CONSTRAINT fee_structure_items_fee_structure_id_fkey FOREIGN KEY (fee_structure_id) REFERENCES public.fee_structures(id) ON DELETE CASCADE;


--
-- Name: fee_structure_versions fee_structure_versions_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_structure_versions
    ADD CONSTRAINT fee_structure_versions_created_by_fkey FOREIGN KEY (created_by) REFERENCES auth.users(id);


--
-- Name: fee_structures fee_structures_academic_year_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_structures
    ADD CONSTRAINT fee_structures_academic_year_id_fkey FOREIGN KEY (academic_year_id) REFERENCES public.academic_years(id) ON DELETE CASCADE;


--
-- Name: fee_structures fee_structures_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_structures
    ADD CONSTRAINT fee_structures_class_id_fkey FOREIGN KEY (class_id) REFERENCES public.classes(id) ON DELETE CASCADE;


--
-- Name: fee_student_assignments fee_student_assignments_academic_year_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_student_assignments
    ADD CONSTRAINT fee_student_assignments_academic_year_fkey FOREIGN KEY (academic_year_id) REFERENCES public.academic_years(id) ON DELETE CASCADE;


--
-- Name: fee_student_assignments fee_student_assignments_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_student_assignments
    ADD CONSTRAINT fee_student_assignments_created_by_fkey FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: fee_student_assignments fee_student_assignments_structure_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_student_assignments
    ADD CONSTRAINT fee_student_assignments_structure_fkey FOREIGN KEY (fee_structure_id) REFERENCES public.fee_structures(id) ON DELETE CASCADE;


--
-- Name: fee_student_assignments fee_student_assignments_student_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_student_assignments
    ADD CONSTRAINT fee_student_assignments_student_fkey FOREIGN KEY (student_id) REFERENCES public.students(id) ON DELETE CASCADE;


--
-- Name: fee_transactions fee_transactions_category_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_transactions
    ADD CONSTRAINT fee_transactions_category_id_fkey FOREIGN KEY (category_id) REFERENCES public.fee_categories(id) ON DELETE RESTRICT;


--
-- Name: fee_transactions fee_transactions_discount_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_transactions
    ADD CONSTRAINT fee_transactions_discount_id_fkey FOREIGN KEY (discount_id) REFERENCES public.fee_discounts(id);


--
-- Name: fee_transactions fee_transactions_fee_structure_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_transactions
    ADD CONSTRAINT fee_transactions_fee_structure_id_fkey FOREIGN KEY (fee_structure_id) REFERENCES public.fee_structures(id) ON DELETE SET NULL;


--
-- Name: fee_transactions fee_transactions_fine_rule_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_transactions
    ADD CONSTRAINT fee_transactions_fine_rule_id_fkey FOREIGN KEY (fine_rule_id) REFERENCES public.fine_rules(id);


--
-- Name: fee_transactions fee_transactions_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_transactions
    ADD CONSTRAINT fee_transactions_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.students(id) ON DELETE CASCADE;


--
-- Name: finance_transactions finance_transactions_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.finance_transactions
    ADD CONSTRAINT finance_transactions_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.organizations(id) ON DELETE CASCADE;


--
-- Name: chart_of_accounts fk_chart_of_accounts_parent; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.chart_of_accounts
    ADD CONSTRAINT fk_chart_of_accounts_parent FOREIGN KEY (parent_id) REFERENCES public.chart_of_accounts(id) ON DELETE SET NULL;


--
-- Name: fee_payments fk_fee_payments_student; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fee_payments
    ADD CONSTRAINT fk_fee_payments_student FOREIGN KEY (student_id) REFERENCES public.students(id) ON DELETE SET NULL;


--
-- Name: journal_entries fk_journal_entries_voucher; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.journal_entries
    ADD CONSTRAINT fk_journal_entries_voucher FOREIGN KEY (voucher_id) REFERENCES public.vouchers(id) ON DELETE CASCADE;


--
-- Name: grading_rules grading_rules_academic_year_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.grading_rules
    ADD CONSTRAINT grading_rules_academic_year_id_fkey FOREIGN KEY (academic_year_id) REFERENCES public.academic_years(id) ON DELETE CASCADE;


--
-- Name: income_heads income_heads_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.income_heads
    ADD CONSTRAINT income_heads_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.organizations(id) ON DELETE CASCADE;


--
-- Name: inventory_issuance_items inventory_issuance_items_issuance_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_issuance_items
    ADD CONSTRAINT inventory_issuance_items_issuance_id_fkey FOREIGN KEY (issuance_id) REFERENCES public.inventory_issuances(id) ON DELETE CASCADE;


--
-- Name: inventory_issuance_items inventory_issuance_items_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_issuance_items
    ADD CONSTRAINT inventory_issuance_items_item_id_fkey FOREIGN KEY (item_id) REFERENCES public.inventory_items(id);


--
-- Name: inventory_issuances inventory_issuances_issued_to_staff_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_issuances
    ADD CONSTRAINT inventory_issuances_issued_to_staff_id_fkey FOREIGN KEY (issued_to_staff_id) REFERENCES public.staff(id);


--
-- Name: inventory_items inventory_items_category_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_items
    ADD CONSTRAINT inventory_items_category_id_fkey FOREIGN KEY (category_id) REFERENCES public.inventory_categories(id);


--
-- Name: inventory_purchase_items inventory_purchase_items_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_purchase_items
    ADD CONSTRAINT inventory_purchase_items_item_id_fkey FOREIGN KEY (item_id) REFERENCES public.inventory_items(id);


--
-- Name: inventory_purchase_items inventory_purchase_items_purchase_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_purchase_items
    ADD CONSTRAINT inventory_purchase_items_purchase_id_fkey FOREIGN KEY (purchase_id) REFERENCES public.inventory_purchases(id) ON DELETE CASCADE;


--
-- Name: inventory_purchases inventory_purchases_supplier_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_purchases
    ADD CONSTRAINT inventory_purchases_supplier_id_fkey FOREIGN KEY (supplier_id) REFERENCES public.inventory_suppliers(id);


--
-- Name: inventory_purchases inventory_purchases_voucher_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_purchases
    ADD CONSTRAINT inventory_purchases_voucher_id_fkey FOREIGN KEY (voucher_id) REFERENCES public.vouchers(id);


--
-- Name: inventory_sale_items inventory_sale_items_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_sale_items
    ADD CONSTRAINT inventory_sale_items_item_id_fkey FOREIGN KEY (item_id) REFERENCES public.inventory_items(id);


--
-- Name: inventory_sale_items inventory_sale_items_sale_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_sale_items
    ADD CONSTRAINT inventory_sale_items_sale_id_fkey FOREIGN KEY (sale_id) REFERENCES public.inventory_sales(id) ON DELETE CASCADE;


--
-- Name: inventory_sales inventory_sales_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_sales
    ADD CONSTRAINT inventory_sales_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.students(id);


--
-- Name: inventory_sales inventory_sales_voucher_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_sales
    ADD CONSTRAINT inventory_sales_voucher_id_fkey FOREIGN KEY (voucher_id) REFERENCES public.vouchers(id);


--
-- Name: inventory_stock_movements inventory_stock_movements_academic_year_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_stock_movements
    ADD CONSTRAINT inventory_stock_movements_academic_year_id_fkey FOREIGN KEY (academic_year_id) REFERENCES public.academic_years(id);


--
-- Name: inventory_stock_movements inventory_stock_movements_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_stock_movements
    ADD CONSTRAINT inventory_stock_movements_item_id_fkey FOREIGN KEY (item_id) REFERENCES public.inventory_items(id) ON DELETE CASCADE;


--
-- Name: inventory_transactions inventory_transactions_product_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.inventory_transactions
    ADD CONSTRAINT inventory_transactions_product_id_fkey FOREIGN KEY (product_id) REFERENCES public.products(id) ON DELETE CASCADE;


--
-- Name: journal_entries journal_entries_voucher_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.journal_entries
    ADD CONSTRAINT journal_entries_voucher_id_fkey FOREIGN KEY (voucher_id) REFERENCES public.vouchers(id) ON DELETE CASCADE;


--
-- Name: leave_balances leave_balances_staff_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.leave_balances
    ADD CONSTRAINT leave_balances_staff_id_fkey FOREIGN KEY (staff_id) REFERENCES public.staff(id) ON DELETE CASCADE;


--
-- Name: leaves leaves_staff_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.leaves
    ADD CONSTRAINT leaves_staff_id_fkey FOREIGN KEY (staff_id) REFERENCES public.staff(id) ON DELETE CASCADE;


--
-- Name: leaves leaves_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.leaves
    ADD CONSTRAINT leaves_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.students(id) ON DELETE CASCADE;


--
-- Name: notification_history notification_history_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.notification_history
    ADD CONSTRAINT notification_history_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.students(id);


--
-- Name: notifications notifications_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.notifications
    ADD CONSTRAINT notifications_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.organizations(id) ON DELETE CASCADE;


--
-- Name: payment_allocations payment_allocations_category_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.payment_allocations
    ADD CONSTRAINT payment_allocations_category_id_fkey FOREIGN KEY (category_id) REFERENCES public.fee_categories(id) ON DELETE RESTRICT;


--
-- Name: payment_allocations payment_allocations_payment_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.payment_allocations
    ADD CONSTRAINT payment_allocations_payment_id_fkey FOREIGN KEY (payment_id) REFERENCES public.fee_payments(id) ON DELETE CASCADE;


--
-- Name: payment_refunds payment_refunds_approved_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.payment_refunds
    ADD CONSTRAINT payment_refunds_approved_by_fkey FOREIGN KEY (approved_by) REFERENCES auth.users(id);


--
-- Name: payment_refunds payment_refunds_invoice_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.payment_refunds
    ADD CONSTRAINT payment_refunds_invoice_id_fkey FOREIGN KEY (invoice_id) REFERENCES public.fee_invoices(id);


--
-- Name: payment_refunds payment_refunds_payment_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.payment_refunds
    ADD CONSTRAINT payment_refunds_payment_id_fkey FOREIGN KEY (payment_id) REFERENCES public.fee_payments(id);


--
-- Name: pending_admissions pending_admissions_academic_year_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.pending_admissions
    ADD CONSTRAINT pending_admissions_academic_year_id_fkey FOREIGN KEY (academic_year_id) REFERENCES public.academic_years(id) ON DELETE SET NULL;


--
-- Name: pending_admissions pending_admissions_approved_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.pending_admissions
    ADD CONSTRAINT pending_admissions_approved_student_id_fkey FOREIGN KEY (approved_student_id) REFERENCES public.students(id) ON DELETE SET NULL;


--
-- Name: pending_admissions pending_admissions_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.pending_admissions
    ADD CONSTRAINT pending_admissions_class_id_fkey FOREIGN KEY (class_id) REFERENCES public.classes(id) ON DELETE SET NULL;


--
-- Name: pending_admissions pending_admissions_reviewed_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.pending_admissions
    ADD CONSTRAINT pending_admissions_reviewed_by_fkey FOREIGN KEY (reviewed_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: pending_admissions pending_admissions_section_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.pending_admissions
    ADD CONSTRAINT pending_admissions_section_id_fkey FOREIGN KEY (section_id) REFERENCES public.sections(id) ON DELETE SET NULL;


--
-- Name: products products_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.products
    ADD CONSTRAINT products_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.organizations(id) ON DELETE CASCADE;


--
-- Name: profiles profiles_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_id_fkey FOREIGN KEY (id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: profiles profiles_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.organizations(id);


--
-- Name: questions questions_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.questions
    ADD CONSTRAINT questions_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.organizations(id) ON DELETE CASCADE;


--
-- Name: questions questions_subject_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.questions
    ADD CONSTRAINT questions_subject_id_fkey FOREIGN KEY (subject_id) REFERENCES public.subjects(id);


--
-- Name: result_publish_log result_publish_log_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.result_publish_log
    ADD CONSTRAINT result_publish_log_class_id_fkey FOREIGN KEY (class_id) REFERENCES public.classes(id);


--
-- Name: result_publish_log result_publish_log_published_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.result_publish_log
    ADD CONSTRAINT result_publish_log_published_by_fkey FOREIGN KEY (published_by) REFERENCES auth.users(id);


--
-- Name: result_publish_log result_publish_log_section_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.result_publish_log
    ADD CONSTRAINT result_publish_log_section_id_fkey FOREIGN KEY (section_id) REFERENCES public.sections(id);


--
-- Name: result_publish_log result_publish_log_term_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.result_publish_log
    ADD CONSTRAINT result_publish_log_term_id_fkey FOREIGN KEY (term_id) REFERENCES public.exam_terms(id);


--
-- Name: salary_advances salary_advances_staff_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.salary_advances
    ADD CONSTRAINT salary_advances_staff_id_fkey FOREIGN KEY (staff_id) REFERENCES public.staff(id) ON DELETE CASCADE;


--
-- Name: salary_balances salary_balances_staff_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.salary_balances
    ADD CONSTRAINT salary_balances_staff_id_fkey FOREIGN KEY (staff_id) REFERENCES public.staff(id) ON DELETE CASCADE;


--
-- Name: salary_categories salary_categories_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.salary_categories
    ADD CONSTRAINT salary_categories_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.organizations(id) ON DELETE CASCADE;


--
-- Name: salary_increments salary_increments_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.salary_increments
    ADD CONSTRAINT salary_increments_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.staff(id);


--
-- Name: salary_increments salary_increments_staff_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.salary_increments
    ADD CONSTRAINT salary_increments_staff_id_fkey FOREIGN KEY (staff_id) REFERENCES public.staff(id) ON DELETE CASCADE;


--
-- Name: salary_notifications salary_notifications_staff_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.salary_notifications
    ADD CONSTRAINT salary_notifications_staff_id_fkey FOREIGN KEY (staff_id) REFERENCES public.staff(id) ON DELETE CASCADE;


--
-- Name: salary_payments salary_payments_staff_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.salary_payments
    ADD CONSTRAINT salary_payments_staff_id_fkey FOREIGN KEY (staff_id) REFERENCES public.staff(id) ON DELETE CASCADE;


--
-- Name: salary_promotions salary_promotions_new_salary_category_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.salary_promotions
    ADD CONSTRAINT salary_promotions_new_salary_category_id_fkey FOREIGN KEY (new_salary_category_id) REFERENCES public.salary_categories(id);


--
-- Name: salary_promotions salary_promotions_old_salary_category_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.salary_promotions
    ADD CONSTRAINT salary_promotions_old_salary_category_id_fkey FOREIGN KEY (old_salary_category_id) REFERENCES public.salary_categories(id);


--
-- Name: salary_promotions salary_promotions_staff_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.salary_promotions
    ADD CONSTRAINT salary_promotions_staff_id_fkey FOREIGN KEY (staff_id) REFERENCES public.staff(id) ON DELETE CASCADE;


--
-- Name: salary_version_history salary_version_history_changed_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.salary_version_history
    ADD CONSTRAINT salary_version_history_changed_by_fkey FOREIGN KEY (changed_by) REFERENCES auth.users(id);


--
-- Name: salary_version_history salary_version_history_salary_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.salary_version_history
    ADD CONSTRAINT salary_version_history_salary_id_fkey FOREIGN KEY (salary_id) REFERENCES public.staff_salaries(id) ON DELETE CASCADE;


--
-- Name: salary_version_history salary_version_history_staff_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.salary_version_history
    ADD CONSTRAINT salary_version_history_staff_id_fkey FOREIGN KEY (staff_id) REFERENCES public.staff(id) ON DELETE CASCADE;


--
-- Name: scholarship_applications scholarship_applications_academic_year_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.scholarship_applications
    ADD CONSTRAINT scholarship_applications_academic_year_id_fkey FOREIGN KEY (academic_year_id) REFERENCES public.academic_years(id);


--
-- Name: scholarship_applications scholarship_applications_approved_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.scholarship_applications
    ADD CONSTRAINT scholarship_applications_approved_by_fkey FOREIGN KEY (approved_by) REFERENCES auth.users(id);


--
-- Name: scholarship_applications scholarship_applications_discount_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.scholarship_applications
    ADD CONSTRAINT scholarship_applications_discount_id_fkey FOREIGN KEY (discount_id) REFERENCES public.fee_discounts(id);


--
-- Name: scholarship_applications scholarship_applications_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.scholarship_applications
    ADD CONSTRAINT scholarship_applications_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.students(id);


--
-- Name: sections sections_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.sections
    ADD CONSTRAINT sections_class_id_fkey FOREIGN KEY (class_id) REFERENCES public.classes(id) ON DELETE CASCADE;


--
-- Name: sections sections_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.sections
    ADD CONSTRAINT sections_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.organizations(id);


--
-- Name: staff_attendance staff_attendance_academic_year_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.staff_attendance
    ADD CONSTRAINT staff_attendance_academic_year_id_fkey FOREIGN KEY (academic_year_id) REFERENCES public.academic_years(id);


--
-- Name: staff_attendance staff_attendance_staff_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.staff_attendance
    ADD CONSTRAINT staff_attendance_staff_id_fkey FOREIGN KEY (staff_id) REFERENCES public.staff(id) ON DELETE CASCADE;


--
-- Name: staff staff_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.staff
    ADD CONSTRAINT staff_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.organizations(id) ON DELETE CASCADE;


--
-- Name: staff_salaries staff_salaries_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.staff_salaries
    ADD CONSTRAINT staff_salaries_created_by_fkey FOREIGN KEY (created_by) REFERENCES auth.users(id);


--
-- Name: staff_salaries staff_salaries_salary_category_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.staff_salaries
    ADD CONSTRAINT staff_salaries_salary_category_id_fkey FOREIGN KEY (salary_category_id) REFERENCES public.salary_categories(id);


--
-- Name: staff_salaries staff_salaries_staff_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.staff_salaries
    ADD CONSTRAINT staff_salaries_staff_id_fkey FOREIGN KEY (staff_id) REFERENCES public.staff(id);


--
-- Name: staff staff_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.staff
    ADD CONSTRAINT staff_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id);


--
-- Name: student_attendance student_attendance_academic_year_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_attendance
    ADD CONSTRAINT student_attendance_academic_year_id_fkey FOREIGN KEY (academic_year_id) REFERENCES public.academic_years(id);


--
-- Name: student_attendance student_attendance_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_attendance
    ADD CONSTRAINT student_attendance_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.students(id) ON DELETE CASCADE;


--
-- Name: student_enrollments student_enrollments_academic_year_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_enrollments
    ADD CONSTRAINT student_enrollments_academic_year_id_fkey FOREIGN KEY (academic_year_id) REFERENCES public.academic_years(id);


--
-- Name: student_enrollments student_enrollments_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_enrollments
    ADD CONSTRAINT student_enrollments_class_id_fkey FOREIGN KEY (class_id) REFERENCES public.classes(id);


--
-- Name: student_enrollments student_enrollments_promoted_from_enrollment_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_enrollments
    ADD CONSTRAINT student_enrollments_promoted_from_enrollment_id_fkey FOREIGN KEY (promoted_from_enrollment_id) REFERENCES public.student_enrollments(id);


--
-- Name: student_enrollments student_enrollments_section_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_enrollments
    ADD CONSTRAINT student_enrollments_section_id_fkey FOREIGN KEY (section_id) REFERENCES public.sections(id);


--
-- Name: student_enrollments student_enrollments_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_enrollments
    ADD CONSTRAINT student_enrollments_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.students(id) ON DELETE CASCADE;


--
-- Name: student_fee_advance student_fee_advance_category_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_fee_advance
    ADD CONSTRAINT student_fee_advance_category_id_fkey FOREIGN KEY (category_id) REFERENCES public.fee_categories(id);


--
-- Name: student_fee_advance student_fee_advance_payment_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_fee_advance
    ADD CONSTRAINT student_fee_advance_payment_id_fkey FOREIGN KEY (payment_id) REFERENCES public.fee_payments(id) ON DELETE SET NULL;


--
-- Name: student_fee_advance student_fee_advance_source_academic_year_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_fee_advance
    ADD CONSTRAINT student_fee_advance_source_academic_year_id_fkey FOREIGN KEY (source_academic_year_id) REFERENCES public.academic_years(id);


--
-- Name: student_fee_advance student_fee_advance_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_fee_advance
    ADD CONSTRAINT student_fee_advance_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.students(id) ON DELETE CASCADE;


--
-- Name: student_fee_dues student_fee_dues_academic_year_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_fee_dues
    ADD CONSTRAINT student_fee_dues_academic_year_id_fkey FOREIGN KEY (academic_year_id) REFERENCES public.academic_years(id);


--
-- Name: student_fee_dues student_fee_dues_category_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_fee_dues
    ADD CONSTRAINT student_fee_dues_category_id_fkey FOREIGN KEY (category_id) REFERENCES public.fee_categories(id);


--
-- Name: student_fee_dues student_fee_dues_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_fee_dues
    ADD CONSTRAINT student_fee_dues_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.students(id) ON DELETE CASCADE;


--
-- Name: student_leave_attachments student_leave_attachments_leave_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_leave_attachments
    ADD CONSTRAINT student_leave_attachments_leave_id_fkey FOREIGN KEY (leave_id) REFERENCES public.student_leaves(id) ON DELETE CASCADE;


--
-- Name: student_leaves student_leaves_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_leaves
    ADD CONSTRAINT student_leaves_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.students(id) ON DELETE CASCADE;


--
-- Name: student_marks_new student_marks_new_entered_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_marks_new
    ADD CONSTRAINT student_marks_new_entered_by_fkey FOREIGN KEY (entered_by) REFERENCES auth.users(id);


--
-- Name: student_marks_new student_marks_new_exam_subject_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_marks_new
    ADD CONSTRAINT student_marks_new_exam_subject_id_fkey FOREIGN KEY (exam_subject_id) REFERENCES public.exam_subjects(id);


--
-- Name: student_marks_new student_marks_new_locked_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_marks_new
    ADD CONSTRAINT student_marks_new_locked_by_fkey FOREIGN KEY (locked_by) REFERENCES auth.users(id);


--
-- Name: student_marks_new student_marks_new_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_marks_new
    ADD CONSTRAINT student_marks_new_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.students(id) ON DELETE CASCADE;


--
-- Name: student_marks_new student_marks_new_term_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_marks_new
    ADD CONSTRAINT student_marks_new_term_id_fkey FOREIGN KEY (term_id) REFERENCES public.exam_terms(id) ON DELETE CASCADE;


--
-- Name: student_siblings student_siblings_sibling_group_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_siblings
    ADD CONSTRAINT student_siblings_sibling_group_id_fkey FOREIGN KEY (sibling_group_id) REFERENCES public.sibling_groups(id) ON DELETE CASCADE;


--
-- Name: student_siblings student_siblings_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.student_siblings
    ADD CONSTRAINT student_siblings_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.students(id) ON DELETE CASCADE;


--
-- Name: students students_academic_year_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.students
    ADD CONSTRAINT students_academic_year_id_fkey FOREIGN KEY (academic_year_id) REFERENCES public.academic_years(id) ON DELETE SET NULL;


--
-- Name: students students_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.students
    ADD CONSTRAINT students_class_id_fkey FOREIGN KEY (class_id) REFERENCES public.classes(id) ON DELETE SET NULL;


--
-- Name: students students_current_fee_structure_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.students
    ADD CONSTRAINT students_current_fee_structure_id_fkey FOREIGN KEY (current_fee_structure_id) REFERENCES public.fee_structures(id) ON DELETE SET NULL;


--
-- Name: students students_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.students
    ADD CONSTRAINT students_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.organizations(id) ON DELETE CASCADE;


--
-- Name: students students_section_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.students
    ADD CONSTRAINT students_section_id_fkey FOREIGN KEY (section_id) REFERENCES public.sections(id);


--
-- Name: students students_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.students
    ADD CONSTRAINT students_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id);


--
-- Name: subjects subjects_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.subjects
    ADD CONSTRAINT subjects_class_id_fkey FOREIGN KEY (class_id) REFERENCES public.classes(id);


--
-- Name: subjects subjects_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.subjects
    ADD CONSTRAINT subjects_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.organizations(id) ON DELETE CASCADE;


--
-- Name: vouchers vouchers_financial_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.vouchers
    ADD CONSTRAINT vouchers_financial_account_id_fkey FOREIGN KEY (financial_account_id) REFERENCES public.financial_accounts(id);


--
-- Name: year_rollover_log year_rollover_log_source_year_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.year_rollover_log
    ADD CONSTRAINT year_rollover_log_source_year_id_fkey FOREIGN KEY (source_year_id) REFERENCES public.academic_years(id);


--
-- Name: year_rollover_log year_rollover_log_target_year_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.year_rollover_log
    ADD CONSTRAINT year_rollover_log_target_year_id_fkey FOREIGN KEY (target_year_id) REFERENCES public.academic_years(id);


--
-- Name: academic_years; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.academic_years ENABLE ROW LEVEL SECURITY;

--
-- Name: academic_years academic_years_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY academic_years_admin_write ON public.academic_years TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: academic_years academic_years_read_public; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY academic_years_read_public ON public.academic_years FOR SELECT TO authenticated, anon USING (true);


--
-- Name: account_credentials; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.account_credentials ENABLE ROW LEVEL SECURITY;

--
-- Name: address_districts; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.address_districts ENABLE ROW LEVEL SECURITY;

--
-- Name: address_districts address_districts_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY address_districts_admin_write ON public.address_districts TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: address_districts address_districts_read_auth; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY address_districts_read_auth ON public.address_districts FOR SELECT TO authenticated USING (true);


--
-- Name: address_police_stations; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.address_police_stations ENABLE ROW LEVEL SECURITY;

--
-- Name: address_police_stations address_police_stations_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY address_police_stations_admin_write ON public.address_police_stations TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: address_police_stations address_police_stations_read_auth; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY address_police_stations_read_auth ON public.address_police_stations FOR SELECT TO authenticated USING (true);


--
-- Name: address_post_offices; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.address_post_offices ENABLE ROW LEVEL SECURITY;

--
-- Name: address_post_offices address_post_offices_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY address_post_offices_admin_write ON public.address_post_offices TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: address_post_offices address_post_offices_read_auth; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY address_post_offices_read_auth ON public.address_post_offices FOR SELECT TO authenticated USING (true);


--
-- Name: address_villages; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.address_villages ENABLE ROW LEVEL SECURITY;

--
-- Name: address_villages address_villages_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY address_villages_admin_write ON public.address_villages TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: address_villages address_villages_read_auth; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY address_villages_read_auth ON public.address_villages FOR SELECT TO authenticated USING (true);


--
-- Name: account_credentials admin_credentials_access; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY admin_credentials_access ON public.account_credentials TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: advance_installments; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.advance_installments ENABLE ROW LEVEL SECURITY;

--
-- Name: advance_installments advance_installments_admin_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY advance_installments_admin_all ON public.advance_installments TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: advance_payments; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.advance_payments ENABLE ROW LEVEL SECURITY;

--
-- Name: advance_payments advance_payments_admin_accountant_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY advance_payments_admin_accountant_all ON public.advance_payments TO authenticated USING (public.has_role(ARRAY['admin'::text, 'accountant'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'accountant'::text]));


--
-- Name: attendance_holidays; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.attendance_holidays ENABLE ROW LEVEL SECURITY;

--
-- Name: attendance_holidays attendance_holidays_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY attendance_holidays_admin_write ON public.attendance_holidays TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: attendance_holidays attendance_holidays_read_auth; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY attendance_holidays_read_auth ON public.attendance_holidays FOR SELECT TO authenticated USING (true);


--
-- Name: attendance_settings; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.attendance_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: attendance_settings attendance_settings_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY attendance_settings_admin_write ON public.attendance_settings TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: attendance_settings attendance_settings_read_all_auth; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY attendance_settings_read_all_auth ON public.attendance_settings FOR SELECT TO authenticated USING (true);


--
-- Name: audit_logs; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.audit_logs ENABLE ROW LEVEL SECURITY;

--
-- Name: audit_logs audit_logs_admin_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY audit_logs_admin_read ON public.audit_logs FOR SELECT TO authenticated USING (public.is_admin());


--
-- Name: certificate_templates; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.certificate_templates ENABLE ROW LEVEL SECURITY;

--
-- Name: certificate_templates certificate_templates_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY certificate_templates_admin_write ON public.certificate_templates TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: certificate_templates certificate_templates_read_auth; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY certificate_templates_read_auth ON public.certificate_templates FOR SELECT TO authenticated USING (true);


--
-- Name: chart_of_accounts; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.chart_of_accounts ENABLE ROW LEVEL SECURITY;

--
-- Name: chart_of_accounts chart_of_accounts_admin_accountant_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY chart_of_accounts_admin_accountant_all ON public.chart_of_accounts TO authenticated USING (public.has_role(ARRAY['admin'::text, 'accountant'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'accountant'::text]));


--
-- Name: classes; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.classes ENABLE ROW LEVEL SECURITY;

--
-- Name: classes classes_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY classes_admin_write ON public.classes TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: classes classes_read_public; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY classes_read_public ON public.classes FOR SELECT TO authenticated, anon USING (true);


--
-- Name: compiled_results; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.compiled_results ENABLE ROW LEVEL SECURITY;

--
-- Name: compiled_results compiled_results_admin_teacher_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY compiled_results_admin_teacher_all ON public.compiled_results TO authenticated USING (public.has_role(ARRAY['admin'::text, 'teacher'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'teacher'::text]));


--
-- Name: compiled_results compiled_results_student_own; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY compiled_results_student_own ON public.compiled_results FOR SELECT TO authenticated USING ((student_id IN ( SELECT students.id
   FROM public.students
  WHERE (students.user_id = auth.uid()))));


--
-- Name: download_items; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.download_items ENABLE ROW LEVEL SECURITY;

--
-- Name: download_items download_items_auth_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY download_items_auth_all ON public.download_items TO authenticated USING (true) WITH CHECK (true);


--
-- Name: download_items download_items_public_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY download_items_public_read ON public.download_items FOR SELECT TO authenticated, anon USING ((is_active = true));


--
-- Name: download_items downloads_public_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY downloads_public_read ON public.download_items FOR SELECT TO authenticated, anon USING ((is_active = true));


--
-- Name: exam_settings_new; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.exam_settings_new ENABLE ROW LEVEL SECURITY;

--
-- Name: exam_settings_new exam_settings_new_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY exam_settings_new_admin_write ON public.exam_settings_new TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: exam_settings_new exam_settings_new_read_auth; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY exam_settings_new_read_auth ON public.exam_settings_new FOR SELECT TO authenticated USING (true);


--
-- Name: exam_subjects; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.exam_subjects ENABLE ROW LEVEL SECURITY;

--
-- Name: exam_subjects exam_subjects_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY exam_subjects_admin_write ON public.exam_subjects TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: exam_subjects exam_subjects_read_auth; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY exam_subjects_read_auth ON public.exam_subjects FOR SELECT TO authenticated USING (true);


--
-- Name: exam_terms; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.exam_terms ENABLE ROW LEVEL SECURITY;

--
-- Name: exam_terms exam_terms_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY exam_terms_admin_write ON public.exam_terms TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: exam_terms exam_terms_read_auth; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY exam_terms_read_auth ON public.exam_terms FOR SELECT TO authenticated USING (true);


--
-- Name: expense_heads; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.expense_heads ENABLE ROW LEVEL SECURITY;

--
-- Name: expense_heads expense_heads_admin_accountant_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY expense_heads_admin_accountant_all ON public.expense_heads TO authenticated USING (public.has_role(ARRAY['admin'::text, 'accountant'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'accountant'::text]));


--
-- Name: school_features features_public_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY features_public_read ON public.school_features FOR SELECT TO authenticated, anon USING ((is_active = true));


--
-- Name: fee_assignment_history; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.fee_assignment_history ENABLE ROW LEVEL SECURITY;

--
-- Name: fee_assignment_history fee_assignment_history_admin_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY fee_assignment_history_admin_all ON public.fee_assignment_history TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: fee_categories; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.fee_categories ENABLE ROW LEVEL SECURITY;

--
-- Name: fee_categories fee_categories_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY fee_categories_admin_write ON public.fee_categories TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: fee_categories fee_categories_read_auth; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY fee_categories_read_auth ON public.fee_categories FOR SELECT TO authenticated USING (true);


--
-- Name: fee_discounts; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.fee_discounts ENABLE ROW LEVEL SECURITY;

--
-- Name: fee_discounts fee_discounts_admin_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY fee_discounts_admin_all ON public.fee_discounts TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: fee_discounts fee_discounts_authenticated_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY fee_discounts_authenticated_read ON public.fee_discounts FOR SELECT TO authenticated USING (true);


--
-- Name: fee_invoice_items; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.fee_invoice_items ENABLE ROW LEVEL SECURITY;

--
-- Name: fee_invoice_items fee_invoice_items_admin_accountant_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY fee_invoice_items_admin_accountant_all ON public.fee_invoice_items TO authenticated USING (public.has_role(ARRAY['admin'::text, 'accountant'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'accountant'::text]));


--
-- Name: fee_invoices; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.fee_invoices ENABLE ROW LEVEL SECURITY;

--
-- Name: fee_invoices fee_invoices_admin_accountant_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY fee_invoices_admin_accountant_all ON public.fee_invoices TO authenticated USING (public.has_role(ARRAY['admin'::text, 'accountant'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'accountant'::text]));


--
-- Name: fee_payments; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.fee_payments ENABLE ROW LEVEL SECURITY;

--
-- Name: fee_payments fee_payments_admin_accountant_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY fee_payments_admin_accountant_all ON public.fee_payments TO authenticated USING (public.has_role(ARRAY['admin'::text, 'accountant'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'accountant'::text]));


--
-- Name: fee_payments fee_payments_student_own; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY fee_payments_student_own ON public.fee_payments FOR SELECT TO authenticated USING ((student_id IN ( SELECT students.id
   FROM public.students
  WHERE (students.user_id = auth.uid()))));


--
-- Name: fee_structure_items; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.fee_structure_items ENABLE ROW LEVEL SECURITY;

--
-- Name: fee_structure_items fee_structure_items_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY fee_structure_items_admin_write ON public.fee_structure_items TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: fee_structure_items fee_structure_items_read_auth; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY fee_structure_items_read_auth ON public.fee_structure_items FOR SELECT TO authenticated USING (true);


--
-- Name: fee_structure_versions; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.fee_structure_versions ENABLE ROW LEVEL SECURITY;

--
-- Name: fee_structure_versions fee_structure_versions_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY fee_structure_versions_admin_write ON public.fee_structure_versions TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: fee_structure_versions fee_structure_versions_read_auth; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY fee_structure_versions_read_auth ON public.fee_structure_versions FOR SELECT TO authenticated USING (true);


--
-- Name: fee_structures; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.fee_structures ENABLE ROW LEVEL SECURITY;

--
-- Name: fee_structures fee_structures_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY fee_structures_admin_write ON public.fee_structures TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: fee_structures fee_structures_read_auth; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY fee_structures_read_auth ON public.fee_structures FOR SELECT TO authenticated USING (true);


--
-- Name: fee_student_assignments; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.fee_student_assignments ENABLE ROW LEVEL SECURITY;

--
-- Name: fee_student_assignments fee_student_assignments_accountant_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY fee_student_assignments_accountant_read ON public.fee_student_assignments FOR SELECT TO authenticated USING (public.has_role(ARRAY['admin'::text, 'accountant'::text]));


--
-- Name: fee_student_assignments fee_student_assignments_admin_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY fee_student_assignments_admin_all ON public.fee_student_assignments TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: fee_transactions; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.fee_transactions ENABLE ROW LEVEL SECURITY;

--
-- Name: fee_transactions fee_transactions_admin_accountant_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY fee_transactions_admin_accountant_all ON public.fee_transactions TO authenticated USING (public.has_role(ARRAY['admin'::text, 'accountant'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'accountant'::text]));


--
-- Name: finance_heads; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.finance_heads ENABLE ROW LEVEL SECURITY;

--
-- Name: finance_heads finance_heads_admin_accountant_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY finance_heads_admin_accountant_all ON public.finance_heads TO authenticated USING (public.has_role(ARRAY['admin'::text, 'accountant'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'accountant'::text]));


--
-- Name: finance_transactions; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.finance_transactions ENABLE ROW LEVEL SECURITY;

--
-- Name: finance_transactions finance_transactions_admin_accountant_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY finance_transactions_admin_accountant_all ON public.finance_transactions TO authenticated USING (public.has_role(ARRAY['admin'::text, 'accountant'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'accountant'::text]));


--
-- Name: financial_accounts; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.financial_accounts ENABLE ROW LEVEL SECURITY;

--
-- Name: financial_accounts financial_accounts_admin_accountant_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY financial_accounts_admin_accountant_all ON public.financial_accounts TO authenticated USING (public.has_role(ARRAY['admin'::text, 'accountant'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'accountant'::text]));


--
-- Name: fine_rules; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.fine_rules ENABLE ROW LEVEL SECURITY;

--
-- Name: fine_rules fine_rules_admin_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY fine_rules_admin_all ON public.fine_rules TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: fine_rules fine_rules_authenticated_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY fine_rules_authenticated_read ON public.fine_rules FOR SELECT TO authenticated USING (true);


--
-- Name: gallery_images; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.gallery_images ENABLE ROW LEVEL SECURITY;

--
-- Name: gallery_images gallery_images_auth_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY gallery_images_auth_all ON public.gallery_images TO authenticated USING (true) WITH CHECK (true);


--
-- Name: gallery_images gallery_images_public_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY gallery_images_public_read ON public.gallery_images FOR SELECT TO authenticated, anon USING ((is_active = true));


--
-- Name: gallery_images gallery_public_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY gallery_public_read ON public.gallery_images FOR SELECT TO authenticated, anon USING ((is_active = true));


--
-- Name: grading_rules; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.grading_rules ENABLE ROW LEVEL SECURITY;

--
-- Name: grading_rules grading_rules_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY grading_rules_admin_write ON public.grading_rules TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: grading_rules grading_rules_read_auth; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY grading_rules_read_auth ON public.grading_rules FOR SELECT TO authenticated USING (true);


--
-- Name: grading_system; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.grading_system ENABLE ROW LEVEL SECURITY;

--
-- Name: grading_system grading_system_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY grading_system_admin_write ON public.grading_system TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: grading_system grading_system_read_auth; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY grading_system_read_auth ON public.grading_system FOR SELECT TO authenticated USING (true);


--
-- Name: income_heads; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.income_heads ENABLE ROW LEVEL SECURITY;

--
-- Name: income_heads income_heads_admin_accountant_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY income_heads_admin_accountant_all ON public.income_heads TO authenticated USING (public.has_role(ARRAY['admin'::text, 'accountant'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'accountant'::text]));


--
-- Name: inventory_categories; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.inventory_categories ENABLE ROW LEVEL SECURITY;

--
-- Name: inventory_categories inventory_categories_admin_store_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY inventory_categories_admin_store_all ON public.inventory_categories TO authenticated USING (public.has_role(ARRAY['admin'::text, 'store'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'store'::text]));


--
-- Name: inventory_issuance_items; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.inventory_issuance_items ENABLE ROW LEVEL SECURITY;

--
-- Name: inventory_issuance_items inventory_issuance_items_admin_store_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY inventory_issuance_items_admin_store_all ON public.inventory_issuance_items TO authenticated USING (public.has_role(ARRAY['admin'::text, 'store'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'store'::text]));


--
-- Name: inventory_issuances; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.inventory_issuances ENABLE ROW LEVEL SECURITY;

--
-- Name: inventory_issuances inventory_issuances_admin_store_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY inventory_issuances_admin_store_all ON public.inventory_issuances TO authenticated USING (public.has_role(ARRAY['admin'::text, 'store'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'store'::text]));


--
-- Name: inventory_items; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.inventory_items ENABLE ROW LEVEL SECURITY;

--
-- Name: inventory_items inventory_items_admin_store_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY inventory_items_admin_store_all ON public.inventory_items TO authenticated USING (public.has_role(ARRAY['admin'::text, 'store'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'store'::text]));


--
-- Name: inventory_purchase_items; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.inventory_purchase_items ENABLE ROW LEVEL SECURITY;

--
-- Name: inventory_purchase_items inventory_purchase_items_admin_store_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY inventory_purchase_items_admin_store_all ON public.inventory_purchase_items TO authenticated USING (public.has_role(ARRAY['admin'::text, 'store'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'store'::text]));


--
-- Name: inventory_purchases; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.inventory_purchases ENABLE ROW LEVEL SECURITY;

--
-- Name: inventory_purchases inventory_purchases_admin_store_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY inventory_purchases_admin_store_all ON public.inventory_purchases TO authenticated USING (public.has_role(ARRAY['admin'::text, 'store'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'store'::text]));


--
-- Name: inventory_sale_items; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.inventory_sale_items ENABLE ROW LEVEL SECURITY;

--
-- Name: inventory_sale_items inventory_sale_items_admin_store_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY inventory_sale_items_admin_store_all ON public.inventory_sale_items TO authenticated USING (public.has_role(ARRAY['admin'::text, 'store'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'store'::text]));


--
-- Name: inventory_sales; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.inventory_sales ENABLE ROW LEVEL SECURITY;

--
-- Name: inventory_sales inventory_sales_admin_store_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY inventory_sales_admin_store_all ON public.inventory_sales TO authenticated USING (public.has_role(ARRAY['admin'::text, 'store'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'store'::text]));


--
-- Name: inventory_stock_movements; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.inventory_stock_movements ENABLE ROW LEVEL SECURITY;

--
-- Name: inventory_suppliers; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.inventory_suppliers ENABLE ROW LEVEL SECURITY;

--
-- Name: inventory_suppliers inventory_suppliers_admin_store_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY inventory_suppliers_admin_store_all ON public.inventory_suppliers TO authenticated USING (public.has_role(ARRAY['admin'::text, 'store'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'store'::text]));


--
-- Name: inventory_transactions; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.inventory_transactions ENABLE ROW LEVEL SECURITY;

--
-- Name: inventory_transactions inventory_transactions_admin_store_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY inventory_transactions_admin_store_all ON public.inventory_transactions TO authenticated USING (public.has_role(ARRAY['admin'::text, 'store'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'store'::text]));


--
-- Name: journal_entries; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.journal_entries ENABLE ROW LEVEL SECURITY;

--
-- Name: journal_entries journal_entries_admin_accountant_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY journal_entries_admin_accountant_all ON public.journal_entries TO authenticated USING (public.has_role(ARRAY['admin'::text, 'accountant'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'accountant'::text]));


--
-- Name: landing_committee; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.landing_committee ENABLE ROW LEVEL SECURITY;

--
-- Name: landing_committee landing_committee_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY landing_committee_admin_write ON public.landing_committee TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: landing_committee landing_committee_public_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY landing_committee_public_read ON public.landing_committee FOR SELECT TO authenticated, anon USING ((is_active = true));


--
-- Name: landing_settings; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.landing_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: landing_settings landing_settings_auth_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY landing_settings_auth_all ON public.landing_settings TO authenticated USING (true) WITH CHECK (true);


--
-- Name: landing_settings landing_settings_public_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY landing_settings_public_read ON public.landing_settings FOR SELECT TO authenticated, anon USING (true);


--
-- Name: leave_balances; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.leave_balances ENABLE ROW LEVEL SECURITY;

--
-- Name: leave_balances leave_balances_admin_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY leave_balances_admin_all ON public.leave_balances TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: leave_balances leave_balances_self_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY leave_balances_self_read ON public.leave_balances FOR SELECT TO authenticated USING ((staff_id IN ( SELECT staff.id
   FROM public.staff
  WHERE (staff.user_id = auth.uid()))));


--
-- Name: leave_categories; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.leave_categories ENABLE ROW LEVEL SECURITY;

--
-- Name: leave_categories leave_categories_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY leave_categories_admin_write ON public.leave_categories TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: leave_categories leave_categories_read_all_auth; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY leave_categories_read_all_auth ON public.leave_categories FOR SELECT TO authenticated USING (true);


--
-- Name: leaves; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.leaves ENABLE ROW LEVEL SECURITY;

--
-- Name: leaves leaves_admin_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY leaves_admin_all ON public.leaves TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: leaves leaves_self_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY leaves_self_read ON public.leaves FOR SELECT TO authenticated USING (((staff_id IN ( SELECT staff.id
   FROM public.staff
  WHERE (staff.user_id = auth.uid()))) OR (student_id IN ( SELECT students.id
   FROM public.students
  WHERE (students.user_id = auth.uid())))));


--
-- Name: migration_log; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.migration_log ENABLE ROW LEVEL SECURITY;

--
-- Name: migration_log migration_log_admin_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY migration_log_admin_read ON public.migration_log FOR SELECT TO authenticated USING (public.is_admin());


--
-- Name: notices; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.notices ENABLE ROW LEVEL SECURITY;

--
-- Name: notices notices_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY notices_admin_write ON public.notices TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: notices notices_public_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY notices_public_read ON public.notices FOR SELECT TO authenticated, anon USING (true);


--
-- Name: notices notices_read_auth; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY notices_read_auth ON public.notices FOR SELECT TO authenticated USING (true);


--
-- Name: notification_history; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.notification_history ENABLE ROW LEVEL SECURITY;

--
-- Name: notification_history notification_history_admin_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY notification_history_admin_all ON public.notification_history TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: notification_settings; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.notification_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: notification_settings notification_settings_admin_only; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY notification_settings_admin_only ON public.notification_settings TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: notifications; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;

--
-- Name: notifications notifications_admin_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY notifications_admin_all ON public.notifications TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: notifications notifications_self_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY notifications_self_read ON public.notifications FOR SELECT TO authenticated USING (((recipient_id = auth.uid()) OR public.is_admin()));


--
-- Name: organizations; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.organizations ENABLE ROW LEVEL SECURITY;

--
-- Name: organizations organizations_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY organizations_admin_write ON public.organizations TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: organizations organizations_read_auth; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY organizations_read_auth ON public.organizations FOR SELECT TO authenticated USING (true);


--
-- Name: payment_allocations; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.payment_allocations ENABLE ROW LEVEL SECURITY;

--
-- Name: payment_allocations payment_allocations_admin_accountant_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY payment_allocations_admin_accountant_all ON public.payment_allocations TO authenticated USING (public.has_role(ARRAY['admin'::text, 'accountant'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'accountant'::text]));


--
-- Name: payment_refunds; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.payment_refunds ENABLE ROW LEVEL SECURITY;

--
-- Name: payment_refunds payment_refunds_admin_accountant_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY payment_refunds_admin_accountant_all ON public.payment_refunds TO authenticated USING (public.has_role(ARRAY['admin'::text, 'accountant'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'accountant'::text]));


--
-- Name: pending_admissions; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.pending_admissions ENABLE ROW LEVEL SECURITY;

--
-- Name: pending_admissions pending_admissions_delete_admin_only; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY pending_admissions_delete_admin_only ON public.pending_admissions FOR DELETE TO authenticated USING (public.has_role(ARRAY['admin'::text]));


--
-- Name: pending_admissions pending_admissions_insert_public; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY pending_admissions_insert_public ON public.pending_admissions FOR INSERT TO authenticated, anon WITH CHECK (true);


--
-- Name: pending_admissions pending_admissions_select_admin_teacher; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY pending_admissions_select_admin_teacher ON public.pending_admissions FOR SELECT TO authenticated USING (public.has_role(ARRAY['admin'::text, 'teacher'::text]));


--
-- Name: pending_admissions pending_admissions_update_admin_teacher; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY pending_admissions_update_admin_teacher ON public.pending_admissions FOR UPDATE TO authenticated USING (public.has_role(ARRAY['admin'::text, 'teacher'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'teacher'::text]));


--
-- Name: pending_auth_creation pending_auth_admin_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY pending_auth_admin_all ON public.pending_auth_creation TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: pending_auth_creation; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.pending_auth_creation ENABLE ROW LEVEL SECURITY;

--
-- Name: products; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.products ENABLE ROW LEVEL SECURITY;

--
-- Name: products products_admin_store_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY products_admin_store_all ON public.products TO authenticated USING (public.has_role(ARRAY['admin'::text, 'store'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'store'::text]));


--
-- Name: profiles; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;

--
-- Name: profiles profiles_admin_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY profiles_admin_all ON public.profiles TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: profiles profiles_select_own; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY profiles_select_own ON public.profiles FOR SELECT TO authenticated USING ((auth.uid() = id));


--
-- Name: profiles profiles_update_own; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY profiles_update_own ON public.profiles FOR UPDATE TO authenticated USING ((auth.uid() = id)) WITH CHECK ((auth.uid() = id));


--
-- Name: questions; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.questions ENABLE ROW LEVEL SECURITY;

--
-- Name: questions questions_admin_teacher_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY questions_admin_teacher_all ON public.questions TO authenticated USING (public.has_role(ARRAY['admin'::text, 'teacher'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'teacher'::text]));


--
-- Name: result_publish_log; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.result_publish_log ENABLE ROW LEVEL SECURITY;

--
-- Name: result_publish_log result_publish_log_admin_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY result_publish_log_admin_all ON public.result_publish_log TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: role_menu_permissions; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.role_menu_permissions ENABLE ROW LEVEL SECURITY;

--
-- Name: role_menu_permissions role_menu_perms_delete; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY role_menu_perms_delete ON public.role_menu_permissions FOR DELETE TO authenticated USING (public.is_admin());


--
-- Name: role_menu_permissions role_menu_perms_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY role_menu_perms_insert ON public.role_menu_permissions FOR INSERT TO authenticated WITH CHECK (public.is_admin());


--
-- Name: role_menu_permissions role_menu_perms_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY role_menu_perms_read ON public.role_menu_permissions FOR SELECT TO authenticated USING (true);


--
-- Name: role_menu_permissions role_menu_perms_update; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY role_menu_perms_update ON public.role_menu_permissions FOR UPDATE TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: roles; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.roles ENABLE ROW LEVEL SECURITY;

--
-- Name: roles roles_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY roles_admin_write ON public.roles TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: roles roles_read_auth; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY roles_read_auth ON public.roles FOR SELECT TO authenticated USING (true);


--
-- Name: salary_advances; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.salary_advances ENABLE ROW LEVEL SECURITY;

--
-- Name: salary_advances salary_advances_admin_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY salary_advances_admin_all ON public.salary_advances TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: salary_balances; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.salary_balances ENABLE ROW LEVEL SECURITY;

--
-- Name: salary_balances salary_balances_admin_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY salary_balances_admin_all ON public.salary_balances TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: salary_categories; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.salary_categories ENABLE ROW LEVEL SECURITY;

--
-- Name: salary_categories salary_categories_accountant_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY salary_categories_accountant_read ON public.salary_categories FOR SELECT TO authenticated USING (public.has_role(ARRAY['admin'::text, 'accountant'::text]));


--
-- Name: salary_categories salary_categories_admin_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY salary_categories_admin_all ON public.salary_categories TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: salary_increments; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.salary_increments ENABLE ROW LEVEL SECURITY;

--
-- Name: salary_increments salary_increments_admin_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY salary_increments_admin_all ON public.salary_increments TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: salary_notifications; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.salary_notifications ENABLE ROW LEVEL SECURITY;

--
-- Name: salary_notifications salary_notifications_admin_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY salary_notifications_admin_all ON public.salary_notifications TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: salary_notifications salary_notifications_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY salary_notifications_select ON public.salary_notifications FOR SELECT TO authenticated USING ((public.is_admin() OR (staff_id IN ( SELECT staff.id
   FROM public.staff
  WHERE (staff.user_id = auth.uid())))));


--
-- Name: salary_payments; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.salary_payments ENABLE ROW LEVEL SECURITY;

--
-- Name: salary_payments salary_payments_accountant_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY salary_payments_accountant_read ON public.salary_payments FOR SELECT TO authenticated USING (public.has_role(ARRAY['admin'::text, 'accountant'::text]));


--
-- Name: salary_payments salary_payments_admin_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY salary_payments_admin_all ON public.salary_payments TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: salary_promotions; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.salary_promotions ENABLE ROW LEVEL SECURITY;

--
-- Name: salary_promotions salary_promotions_admin_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY salary_promotions_admin_all ON public.salary_promotions TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: salary_version_history; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.salary_version_history ENABLE ROW LEVEL SECURITY;

--
-- Name: salary_version_history salary_version_history_admin_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY salary_version_history_admin_all ON public.salary_version_history TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: scholarship_applications; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.scholarship_applications ENABLE ROW LEVEL SECURITY;

--
-- Name: scholarship_applications scholarship_applications_admin_accountant_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY scholarship_applications_admin_accountant_all ON public.scholarship_applications TO authenticated USING (public.has_role(ARRAY['admin'::text, 'accountant'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'accountant'::text]));


--
-- Name: school_features; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.school_features ENABLE ROW LEVEL SECURITY;

--
-- Name: school_features school_features_auth_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY school_features_auth_all ON public.school_features TO authenticated USING (true) WITH CHECK (true);


--
-- Name: school_features school_features_public_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY school_features_public_read ON public.school_features FOR SELECT TO authenticated, anon USING ((is_active = true));


--
-- Name: school_settings; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.school_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: school_settings school_settings_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY school_settings_admin_write ON public.school_settings TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: school_settings school_settings_anon_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY school_settings_anon_read ON public.school_settings FOR SELECT TO anon USING (true);


--
-- Name: school_settings school_settings_public_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY school_settings_public_read ON public.school_settings FOR SELECT TO authenticated USING (true);


--
-- Name: school_settings school_settings_read_auth; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY school_settings_read_auth ON public.school_settings FOR SELECT TO authenticated USING (true);


--
-- Name: sections; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.sections ENABLE ROW LEVEL SECURITY;

--
-- Name: sections sections_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY sections_admin_write ON public.sections TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: sections sections_read_public; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY sections_read_public ON public.sections FOR SELECT TO authenticated, anon USING (true);


--
-- Name: sibling_groups; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.sibling_groups ENABLE ROW LEVEL SECURITY;

--
-- Name: sibling_groups sibling_groups_admin_teacher_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY sibling_groups_admin_teacher_all ON public.sibling_groups TO authenticated USING (public.has_role(ARRAY['admin'::text, 'teacher'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'teacher'::text]));


--
-- Name: staff; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.staff ENABLE ROW LEVEL SECURITY;

--
-- Name: staff_attendance; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.staff_attendance ENABLE ROW LEVEL SECURITY;

--
-- Name: staff_attendance staff_attendance_admin_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY staff_attendance_admin_all ON public.staff_attendance TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: staff_attendance staff_attendance_self_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY staff_attendance_self_read ON public.staff_attendance FOR SELECT TO authenticated USING ((staff_id IN ( SELECT staff.id
   FROM public.staff
  WHERE (staff.user_id = auth.uid()))));


--
-- Name: staff staff_delete_admin; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY staff_delete_admin ON public.staff FOR DELETE TO authenticated USING (public.is_admin());


--
-- Name: staff staff_insert_admin; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY staff_insert_admin ON public.staff FOR INSERT TO authenticated WITH CHECK (public.is_admin());


--
-- Name: staff staff_public_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY staff_public_read ON public.staff FOR SELECT TO authenticated, anon USING (((status)::text <> 'resigned'::text));


--
-- Name: staff_salaries; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.staff_salaries ENABLE ROW LEVEL SECURITY;

--
-- Name: staff_salaries staff_salaries_accountant_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY staff_salaries_accountant_read ON public.staff_salaries FOR SELECT TO authenticated USING (public.has_role(ARRAY['admin'::text, 'accountant'::text]));


--
-- Name: staff_salaries staff_salaries_admin_only; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY staff_salaries_admin_only ON public.staff_salaries TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: staff staff_select_by_role; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY staff_select_by_role ON public.staff FOR SELECT TO authenticated USING (public.has_role(ARRAY['admin'::text, 'teacher'::text, 'accountant'::text]));


--
-- Name: staff staff_update_admin; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY staff_update_admin ON public.staff FOR UPDATE TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: student_attendance; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.student_attendance ENABLE ROW LEVEL SECURITY;

--
-- Name: student_attendance student_attendance_admin_teacher_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY student_attendance_admin_teacher_all ON public.student_attendance TO authenticated USING (public.has_role(ARRAY['admin'::text, 'teacher'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'teacher'::text]));


--
-- Name: student_attendance student_attendance_student_own; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY student_attendance_student_own ON public.student_attendance FOR SELECT TO authenticated USING ((student_id IN ( SELECT students.id
   FROM public.students
  WHERE (students.user_id = auth.uid()))));


--
-- Name: student_enrollments; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.student_enrollments ENABLE ROW LEVEL SECURITY;

--
-- Name: student_fee_advance; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.student_fee_advance ENABLE ROW LEVEL SECURITY;

--
-- Name: student_fee_advance student_fee_advance_admin_accountant_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY student_fee_advance_admin_accountant_all ON public.student_fee_advance TO authenticated USING (public.has_role(ARRAY['admin'::text, 'accountant'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'accountant'::text]));


--
-- Name: student_fee_dues; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.student_fee_dues ENABLE ROW LEVEL SECURITY;

--
-- Name: student_fee_dues student_fee_dues_admin_accountant_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY student_fee_dues_admin_accountant_all ON public.student_fee_dues TO authenticated USING (public.has_role(ARRAY['admin'::text, 'accountant'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'accountant'::text]));


--
-- Name: student_fee_dues student_fee_dues_student_own; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY student_fee_dues_student_own ON public.student_fee_dues FOR SELECT TO authenticated USING ((student_id IN ( SELECT students.id
   FROM public.students
  WHERE (students.user_id = auth.uid()))));


--
-- Name: student_leave_attachments; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.student_leave_attachments ENABLE ROW LEVEL SECURITY;

--
-- Name: student_leave_attachments student_leave_attachments_admin_teacher_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY student_leave_attachments_admin_teacher_all ON public.student_leave_attachments TO authenticated USING (public.has_role(ARRAY['admin'::text, 'teacher'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'teacher'::text]));


--
-- Name: student_leaves; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.student_leaves ENABLE ROW LEVEL SECURITY;

--
-- Name: student_leaves student_leaves_admin_teacher_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY student_leaves_admin_teacher_all ON public.student_leaves TO authenticated USING (public.has_role(ARRAY['admin'::text, 'teacher'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'teacher'::text]));


--
-- Name: student_leaves student_leaves_staff_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY student_leaves_staff_read ON public.student_leaves FOR SELECT TO authenticated USING (public.has_role(ARRAY['admin'::text, 'teacher'::text, 'staff'::text]));


--
-- Name: student_marks_new student_marks_admin_teacher_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY student_marks_admin_teacher_all ON public.student_marks_new TO authenticated USING (public.has_role(ARRAY['admin'::text, 'teacher'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'teacher'::text]));


--
-- Name: student_marks_new; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.student_marks_new ENABLE ROW LEVEL SECURITY;

--
-- Name: student_marks_new student_marks_student_own; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY student_marks_student_own ON public.student_marks_new FOR SELECT TO authenticated USING ((student_id IN ( SELECT students.id
   FROM public.students
  WHERE (students.user_id = auth.uid()))));


--
-- Name: student_siblings; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.student_siblings ENABLE ROW LEVEL SECURITY;

--
-- Name: student_siblings student_siblings_admin_teacher_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY student_siblings_admin_teacher_all ON public.student_siblings TO authenticated USING (public.has_role(ARRAY['admin'::text, 'teacher'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'teacher'::text]));


--
-- Name: students; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.students ENABLE ROW LEVEL SECURITY;

--
-- Name: students students_delete_by_admin; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY students_delete_by_admin ON public.students FOR DELETE TO authenticated USING (public.is_admin());


--
-- Name: students students_insert_by_admin; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY students_insert_by_admin ON public.students FOR INSERT TO authenticated WITH CHECK (public.is_admin());


--
-- Name: students students_select_by_role; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY students_select_by_role ON public.students FOR SELECT TO authenticated USING (public.has_role(ARRAY['admin'::text, 'teacher'::text, 'accountant'::text, 'staff'::text]));


--
-- Name: students students_update_by_admin; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY students_update_by_admin ON public.students FOR UPDATE TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: students students_view_own; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY students_view_own ON public.students FOR SELECT TO authenticated USING ((user_id = auth.uid()));


--
-- Name: subjects; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.subjects ENABLE ROW LEVEL SECURITY;

--
-- Name: subjects subjects_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY subjects_admin_write ON public.subjects TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: subjects subjects_read_auth; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY subjects_read_auth ON public.subjects FOR SELECT TO authenticated USING (true);


--
-- Name: teacher_profiles; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.teacher_profiles ENABLE ROW LEVEL SECURITY;

--
-- Name: teacher_profiles teacher_profiles_admin_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY teacher_profiles_admin_all ON public.teacher_profiles TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: teacher_profiles teacher_profiles_self_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY teacher_profiles_self_read ON public.teacher_profiles FOR SELECT TO authenticated USING ((user_id = auth.uid()));


--
-- Name: vouchers; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.vouchers ENABLE ROW LEVEL SECURITY;

--
-- Name: vouchers vouchers_admin_accountant_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY vouchers_admin_accountant_all ON public.vouchers TO authenticated USING (public.has_role(ARRAY['admin'::text, 'accountant'::text])) WITH CHECK (public.has_role(ARRAY['admin'::text, 'accountant'::text]));


--
-- Name: year_rollover_log; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.year_rollover_log ENABLE ROW LEVEL SECURITY;

--
-- Name: SCHEMA public; Type: ACL; Schema: -; Owner: postgres
--

REVOKE USAGE ON SCHEMA public FROM PUBLIC;
GRANT ALL ON SCHEMA public TO PUBLIC;
GRANT USAGE ON SCHEMA public TO anon;
GRANT USAGE ON SCHEMA public TO authenticated;
GRANT USAGE ON SCHEMA public TO service_role;
GRANT USAGE ON SCHEMA public TO backup_user;


--
-- Name: FUNCTION create_balance_sheet_account(p_account_name character varying, p_account_category character varying, p_opening_balance numeric, p_account_number character varying, p_bank_name character varying, p_branch_name character varying, p_notes text); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.create_balance_sheet_account(p_account_name character varying, p_account_category character varying, p_opening_balance numeric, p_account_number character varying, p_bank_name character varying, p_branch_name character varying, p_notes text) TO authenticated;
GRANT ALL ON FUNCTION public.create_balance_sheet_account(p_account_name character varying, p_account_category character varying, p_opening_balance numeric, p_account_number character varying, p_bank_name character varying, p_branch_name character varying, p_notes text) TO anon;
GRANT ALL ON FUNCTION public.create_balance_sheet_account(p_account_name character varying, p_account_category character varying, p_opening_balance numeric, p_account_number character varying, p_bank_name character varying, p_branch_name character varying, p_notes text) TO service_role;


--
-- Name: FUNCTION create_inventory_issuance(p_issued_to_type text, p_issued_to_id uuid, p_issued_to_name text, p_items jsonb, p_purpose text); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.create_inventory_issuance(p_issued_to_type text, p_issued_to_id uuid, p_issued_to_name text, p_items jsonb, p_purpose text) TO anon;
GRANT ALL ON FUNCTION public.create_inventory_issuance(p_issued_to_type text, p_issued_to_id uuid, p_issued_to_name text, p_items jsonb, p_purpose text) TO authenticated;


--
-- Name: FUNCTION create_inventory_purchase(p_supplier_id uuid, p_purchase_date date, p_narration text, p_items jsonb, p_status text); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.create_inventory_purchase(p_supplier_id uuid, p_purchase_date date, p_narration text, p_items jsonb, p_status text) TO anon;
GRANT ALL ON FUNCTION public.create_inventory_purchase(p_supplier_id uuid, p_purchase_date date, p_narration text, p_items jsonb, p_status text) TO authenticated;


--
-- Name: FUNCTION create_inventory_sale(p_student_id uuid, p_sale_date date, p_narration text, p_items jsonb, p_status text); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.create_inventory_sale(p_student_id uuid, p_sale_date date, p_narration text, p_items jsonb, p_status text) TO anon;
GRANT ALL ON FUNCTION public.create_inventory_sale(p_student_id uuid, p_sale_date date, p_narration text, p_items jsonb, p_status text) TO authenticated;


--
-- Name: FUNCTION delete_sale_and_restore_stock(p_sale_id uuid); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.delete_sale_and_restore_stock(p_sale_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.delete_sale_and_restore_stock(p_sale_id uuid) TO anon;
GRANT ALL ON FUNCTION public.delete_sale_and_restore_stock(p_sale_id uuid) TO service_role;


--
-- Name: FUNCTION execute_finance_rollover(p_source_year_id uuid, p_target_year_id uuid, p_account_ids uuid[]); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.execute_finance_rollover(p_source_year_id uuid, p_target_year_id uuid, p_account_ids uuid[]) TO service_role;
GRANT ALL ON FUNCTION public.execute_finance_rollover(p_source_year_id uuid, p_target_year_id uuid, p_account_ids uuid[]) TO anon;
GRANT ALL ON FUNCTION public.execute_finance_rollover(p_source_year_id uuid, p_target_year_id uuid, p_account_ids uuid[]) TO authenticated;


--
-- Name: FUNCTION generate_dues_from_structure(p_student_id uuid, p_academic_year_id uuid, p_up_to_month text); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.generate_dues_from_structure(p_student_id uuid, p_academic_year_id uuid, p_up_to_month text) TO anon;
GRANT ALL ON FUNCTION public.generate_dues_from_structure(p_student_id uuid, p_academic_year_id uuid, p_up_to_month text) TO authenticated;
GRANT ALL ON FUNCTION public.generate_dues_from_structure(p_student_id uuid, p_academic_year_id uuid, p_up_to_month text) TO service_role;


--
-- Name: FUNCTION generate_receipt_number(p_prefix character varying); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.generate_receipt_number(p_prefix character varying) TO anon;
GRANT ALL ON FUNCTION public.generate_receipt_number(p_prefix character varying) TO authenticated;
GRANT ALL ON FUNCTION public.generate_receipt_number(p_prefix character varying) TO service_role;


--
-- Name: FUNCTION generate_student_id(p_class_name character varying, p_academic_year integer); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.generate_student_id(p_class_name character varying, p_academic_year integer) TO authenticated;


--
-- Name: FUNCTION get_current_academic_year(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.get_current_academic_year() TO authenticated;


--
-- Name: FUNCTION get_current_uid(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.get_current_uid() TO authenticated;


--
-- Name: FUNCTION get_gpa_from_percentage(p_percentage numeric); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.get_gpa_from_percentage(p_percentage numeric) TO authenticated;
GRANT ALL ON FUNCTION public.get_gpa_from_percentage(p_percentage numeric) TO anon;
GRANT ALL ON FUNCTION public.get_gpa_from_percentage(p_percentage numeric) TO service_role;


--
-- Name: FUNCTION get_grade_from_gpa(p_gpa numeric); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.get_grade_from_gpa(p_gpa numeric) TO authenticated;
GRANT ALL ON FUNCTION public.get_grade_from_gpa(p_gpa numeric) TO anon;
GRANT ALL ON FUNCTION public.get_grade_from_gpa(p_gpa numeric) TO service_role;


--
-- Name: FUNCTION get_grade_from_percentage(p_percentage numeric); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.get_grade_from_percentage(p_percentage numeric) TO authenticated;
GRANT ALL ON FUNCTION public.get_grade_from_percentage(p_percentage numeric) TO anon;
GRANT ALL ON FUNCTION public.get_grade_from_percentage(p_percentage numeric) TO service_role;


--
-- Name: FUNCTION get_student_fee_summary(p_student_id uuid, p_academic_year_id uuid); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.get_student_fee_summary(p_student_id uuid, p_academic_year_id uuid) TO anon;
GRANT ALL ON FUNCTION public.get_student_fee_summary(p_student_id uuid, p_academic_year_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.get_student_fee_summary(p_student_id uuid, p_academic_year_id uuid) TO service_role;


--
-- Name: FUNCTION has_role(roles text[]); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.has_role(roles text[]) TO authenticated;
GRANT ALL ON FUNCTION public.has_role(roles text[]) TO anon;
GRANT ALL ON FUNCTION public.has_role(roles text[]) TO service_role;


--
-- Name: FUNCTION is_admin(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.is_admin() TO authenticated;
GRANT ALL ON FUNCTION public.is_admin() TO anon;


--
-- Name: FUNCTION preview_finance_rollover(p_source_year_id uuid, p_target_year_id uuid); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.preview_finance_rollover(p_source_year_id uuid, p_target_year_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.preview_finance_rollover(p_source_year_id uuid, p_target_year_id uuid) TO anon;
GRANT ALL ON FUNCTION public.preview_finance_rollover(p_source_year_id uuid, p_target_year_id uuid) TO authenticated;


--
-- Name: FUNCTION resync_all_finance_data(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.resync_all_finance_data() TO authenticated;
GRANT ALL ON FUNCTION public.resync_all_finance_data() TO service_role;


--
-- Name: FUNCTION return_issuance_and_restore_stock(p_issuance_id uuid); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.return_issuance_and_restore_stock(p_issuance_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.return_issuance_and_restore_stock(p_issuance_id uuid) TO anon;
GRANT ALL ON FUNCTION public.return_issuance_and_restore_stock(p_issuance_id uuid) TO service_role;


--
-- Name: FUNCTION sync_voucher_to_finance(p_voucher_id uuid); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.sync_voucher_to_finance(p_voucher_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.sync_voucher_to_finance(p_voucher_id uuid) TO anon;
GRANT ALL ON FUNCTION public.sync_voucher_to_finance(p_voucher_id uuid) TO service_role;


--
-- Name: TABLE academic_years; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.academic_years TO anon;
GRANT ALL ON TABLE public.academic_years TO authenticated;
GRANT ALL ON TABLE public.academic_years TO service_role;
GRANT ALL ON TABLE public.academic_years TO PUBLIC;
GRANT SELECT ON TABLE public.academic_years TO backup_user;


--
-- Name: TABLE account_credentials; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.account_credentials TO authenticated;
GRANT ALL ON TABLE public.account_credentials TO service_role;
GRANT SELECT ON TABLE public.account_credentials TO backup_user;


--
-- Name: TABLE staff; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.staff TO anon;
GRANT ALL ON TABLE public.staff TO authenticated;
GRANT ALL ON TABLE public.staff TO service_role;
GRANT ALL ON TABLE public.staff TO PUBLIC;
GRANT SELECT ON TABLE public.staff TO backup_user;


--
-- Name: TABLE active_staff; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.active_staff TO anon;
GRANT ALL ON TABLE public.active_staff TO authenticated;
GRANT ALL ON TABLE public.active_staff TO service_role;
GRANT SELECT ON TABLE public.active_staff TO backup_user;


--
-- Name: TABLE address_districts; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.address_districts TO anon;
GRANT ALL ON TABLE public.address_districts TO authenticated;
GRANT ALL ON TABLE public.address_districts TO service_role;
GRANT ALL ON TABLE public.address_districts TO PUBLIC;
GRANT SELECT ON TABLE public.address_districts TO backup_user;


--
-- Name: TABLE address_police_stations; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.address_police_stations TO anon;
GRANT ALL ON TABLE public.address_police_stations TO authenticated;
GRANT ALL ON TABLE public.address_police_stations TO service_role;
GRANT ALL ON TABLE public.address_police_stations TO PUBLIC;
GRANT SELECT ON TABLE public.address_police_stations TO backup_user;


--
-- Name: TABLE address_post_offices; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.address_post_offices TO anon;
GRANT ALL ON TABLE public.address_post_offices TO authenticated;
GRANT ALL ON TABLE public.address_post_offices TO service_role;
GRANT ALL ON TABLE public.address_post_offices TO PUBLIC;
GRANT SELECT ON TABLE public.address_post_offices TO backup_user;


--
-- Name: TABLE address_villages; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.address_villages TO anon;
GRANT ALL ON TABLE public.address_villages TO authenticated;
GRANT ALL ON TABLE public.address_villages TO service_role;
GRANT ALL ON TABLE public.address_villages TO PUBLIC;
GRANT SELECT ON TABLE public.address_villages TO backup_user;


--
-- Name: TABLE advance_installments; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.advance_installments TO anon;
GRANT ALL ON TABLE public.advance_installments TO authenticated;
GRANT ALL ON TABLE public.advance_installments TO service_role;
GRANT ALL ON TABLE public.advance_installments TO PUBLIC;
GRANT SELECT ON TABLE public.advance_installments TO backup_user;


--
-- Name: TABLE advance_payments; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.advance_payments TO anon;
GRANT ALL ON TABLE public.advance_payments TO authenticated;
GRANT SELECT ON TABLE public.advance_payments TO backup_user;


--
-- Name: TABLE attendance_holidays; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.attendance_holidays TO anon;
GRANT ALL ON TABLE public.attendance_holidays TO authenticated;
GRANT ALL ON TABLE public.attendance_holidays TO service_role;
GRANT SELECT ON TABLE public.attendance_holidays TO backup_user;


--
-- Name: TABLE attendance_settings; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.attendance_settings TO anon;
GRANT ALL ON TABLE public.attendance_settings TO authenticated;
GRANT ALL ON TABLE public.attendance_settings TO service_role;
GRANT SELECT ON TABLE public.attendance_settings TO backup_user;


--
-- Name: TABLE audit_logs; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.audit_logs TO anon;
GRANT ALL ON TABLE public.audit_logs TO authenticated;
GRANT ALL ON TABLE public.audit_logs TO service_role;
GRANT ALL ON TABLE public.audit_logs TO PUBLIC;
GRANT SELECT ON TABLE public.audit_logs TO backup_user;


--
-- Name: TABLE certificate_templates; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.certificate_templates TO anon;
GRANT ALL ON TABLE public.certificate_templates TO authenticated;
GRANT ALL ON TABLE public.certificate_templates TO service_role;
GRANT SELECT ON TABLE public.certificate_templates TO backup_user;


--
-- Name: TABLE chart_of_accounts; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.chart_of_accounts TO anon;
GRANT ALL ON TABLE public.chart_of_accounts TO authenticated;
GRANT ALL ON TABLE public.chart_of_accounts TO service_role;
GRANT SELECT ON TABLE public.chart_of_accounts TO backup_user;


--
-- Name: TABLE classes; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.classes TO anon;
GRANT ALL ON TABLE public.classes TO authenticated;
GRANT ALL ON TABLE public.classes TO service_role;
GRANT ALL ON TABLE public.classes TO PUBLIC;
GRANT SELECT ON TABLE public.classes TO backup_user;


--
-- Name: TABLE compiled_results; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.compiled_results TO anon;
GRANT ALL ON TABLE public.compiled_results TO authenticated;
GRANT ALL ON TABLE public.compiled_results TO service_role;
GRANT SELECT ON TABLE public.compiled_results TO backup_user;


--
-- Name: TABLE fee_categories; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.fee_categories TO PUBLIC;
GRANT ALL ON TABLE public.fee_categories TO anon;
GRANT ALL ON TABLE public.fee_categories TO authenticated;
GRANT ALL ON TABLE public.fee_categories TO service_role;
GRANT SELECT ON TABLE public.fee_categories TO backup_user;


--
-- Name: TABLE fee_structure_items; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.fee_structure_items TO anon;
GRANT ALL ON TABLE public.fee_structure_items TO authenticated;
GRANT ALL ON TABLE public.fee_structure_items TO service_role;
GRANT ALL ON TABLE public.fee_structure_items TO PUBLIC;
GRANT SELECT ON TABLE public.fee_structure_items TO backup_user;


--
-- Name: TABLE fee_structures; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.fee_structures TO anon;
GRANT ALL ON TABLE public.fee_structures TO authenticated;
GRANT ALL ON TABLE public.fee_structures TO service_role;
GRANT SELECT ON TABLE public.fee_structures TO backup_user;


--
-- Name: TABLE fee_student_assignments; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.fee_student_assignments TO authenticated;
GRANT ALL ON TABLE public.fee_student_assignments TO anon;
GRANT ALL ON TABLE public.fee_student_assignments TO service_role;
GRANT SELECT ON TABLE public.fee_student_assignments TO backup_user;


--
-- Name: TABLE sections; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.sections TO anon;
GRANT ALL ON TABLE public.sections TO authenticated;
GRANT ALL ON TABLE public.sections TO service_role;
GRANT ALL ON TABLE public.sections TO PUBLIC;
GRANT SELECT ON TABLE public.sections TO backup_user;


--
-- Name: TABLE students; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.students TO anon;
GRANT ALL ON TABLE public.students TO authenticated;
GRANT ALL ON TABLE public.students TO service_role;
GRANT ALL ON TABLE public.students TO PUBLIC;
GRANT SELECT ON TABLE public.students TO backup_user;


--
-- Name: TABLE current_fee_assignments; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.current_fee_assignments TO authenticated;
GRANT ALL ON TABLE public.current_fee_assignments TO anon;
GRANT ALL ON TABLE public.current_fee_assignments TO service_role;
GRANT SELECT ON TABLE public.current_fee_assignments TO backup_user;


--
-- Name: TABLE salary_categories; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.salary_categories TO anon;
GRANT ALL ON TABLE public.salary_categories TO authenticated;
GRANT ALL ON TABLE public.salary_categories TO service_role;
GRANT ALL ON TABLE public.salary_categories TO PUBLIC;
GRANT SELECT ON TABLE public.salary_categories TO backup_user;


--
-- Name: TABLE staff_salaries; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.staff_salaries TO anon;
GRANT ALL ON TABLE public.staff_salaries TO authenticated;
GRANT ALL ON TABLE public.staff_salaries TO service_role;
GRANT ALL ON TABLE public.staff_salaries TO PUBLIC;
GRANT SELECT ON TABLE public.staff_salaries TO backup_user;


--
-- Name: TABLE current_staff_salaries; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.current_staff_salaries TO authenticated;
GRANT ALL ON TABLE public.current_staff_salaries TO anon;
GRANT ALL ON TABLE public.current_staff_salaries TO service_role;
GRANT SELECT ON TABLE public.current_staff_salaries TO backup_user;


--
-- Name: TABLE download_items; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.download_items TO authenticated;
GRANT SELECT ON TABLE public.download_items TO anon;
GRANT SELECT ON TABLE public.download_items TO backup_user;


--
-- Name: TABLE exam_settings_new; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.exam_settings_new TO anon;
GRANT ALL ON TABLE public.exam_settings_new TO authenticated;
GRANT ALL ON TABLE public.exam_settings_new TO service_role;
GRANT SELECT ON TABLE public.exam_settings_new TO backup_user;


--
-- Name: TABLE exam_subjects; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.exam_subjects TO anon;
GRANT ALL ON TABLE public.exam_subjects TO authenticated;
GRANT ALL ON TABLE public.exam_subjects TO service_role;
GRANT SELECT ON TABLE public.exam_subjects TO backup_user;


--
-- Name: TABLE exam_terms; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.exam_terms TO anon;
GRANT ALL ON TABLE public.exam_terms TO authenticated;
GRANT ALL ON TABLE public.exam_terms TO service_role;
GRANT SELECT ON TABLE public.exam_terms TO backup_user;


--
-- Name: TABLE expense_heads; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.expense_heads TO anon;
GRANT ALL ON TABLE public.expense_heads TO authenticated;
GRANT ALL ON TABLE public.expense_heads TO service_role;
GRANT ALL ON TABLE public.expense_heads TO PUBLIC;
GRANT SELECT ON TABLE public.expense_heads TO backup_user;


--
-- Name: TABLE fee_assignment_history; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.fee_assignment_history TO authenticated;
GRANT ALL ON TABLE public.fee_assignment_history TO anon;
GRANT ALL ON TABLE public.fee_assignment_history TO service_role;
GRANT SELECT ON TABLE public.fee_assignment_history TO backup_user;


--
-- Name: TABLE fee_assignment_summary; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.fee_assignment_summary TO authenticated;
GRANT ALL ON TABLE public.fee_assignment_summary TO anon;
GRANT ALL ON TABLE public.fee_assignment_summary TO service_role;
GRANT SELECT ON TABLE public.fee_assignment_summary TO backup_user;


--
-- Name: TABLE fee_discounts; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.fee_discounts TO anon;
GRANT ALL ON TABLE public.fee_discounts TO authenticated;
GRANT ALL ON TABLE public.fee_discounts TO service_role;
GRANT ALL ON TABLE public.fee_discounts TO PUBLIC;
GRANT SELECT ON TABLE public.fee_discounts TO backup_user;


--
-- Name: TABLE fee_invoice_items; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.fee_invoice_items TO anon;
GRANT ALL ON TABLE public.fee_invoice_items TO authenticated;
GRANT SELECT ON TABLE public.fee_invoice_items TO backup_user;


--
-- Name: TABLE fee_invoices; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.fee_invoices TO anon;
GRANT ALL ON TABLE public.fee_invoices TO authenticated;
GRANT ALL ON TABLE public.fee_invoices TO service_role;
GRANT ALL ON TABLE public.fee_invoices TO PUBLIC;
GRANT SELECT ON TABLE public.fee_invoices TO backup_user;


--
-- Name: TABLE fee_payments; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.fee_payments TO anon;
GRANT ALL ON TABLE public.fee_payments TO authenticated;
GRANT ALL ON TABLE public.fee_payments TO service_role;
GRANT SELECT ON TABLE public.fee_payments TO backup_user;


--
-- Name: TABLE fee_structure_versions; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.fee_structure_versions TO anon;
GRANT ALL ON TABLE public.fee_structure_versions TO authenticated;
GRANT ALL ON TABLE public.fee_structure_versions TO service_role;
GRANT ALL ON TABLE public.fee_structure_versions TO PUBLIC;
GRANT SELECT ON TABLE public.fee_structure_versions TO backup_user;


--
-- Name: TABLE fee_transactions; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.fee_transactions TO anon;
GRANT ALL ON TABLE public.fee_transactions TO authenticated;
GRANT ALL ON TABLE public.fee_transactions TO service_role;
GRANT ALL ON TABLE public.fee_transactions TO PUBLIC;
GRANT SELECT ON TABLE public.fee_transactions TO backup_user;


--
-- Name: TABLE finance_heads; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.finance_heads TO anon;
GRANT ALL ON TABLE public.finance_heads TO authenticated;
GRANT SELECT ON TABLE public.finance_heads TO backup_user;


--
-- Name: TABLE finance_transactions; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.finance_transactions TO anon;
GRANT ALL ON TABLE public.finance_transactions TO authenticated;
GRANT ALL ON TABLE public.finance_transactions TO service_role;
GRANT ALL ON TABLE public.finance_transactions TO PUBLIC;
GRANT SELECT ON TABLE public.finance_transactions TO backup_user;


--
-- Name: TABLE financial_accounts; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.financial_accounts TO anon;
GRANT ALL ON TABLE public.financial_accounts TO authenticated;
GRANT ALL ON TABLE public.financial_accounts TO service_role;
GRANT SELECT ON TABLE public.financial_accounts TO backup_user;


--
-- Name: TABLE financial_years; Type: ACL; Schema: public; Owner: postgres
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.financial_years TO service_role;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.financial_years TO anon;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.financial_years TO authenticated;
GRANT SELECT ON TABLE public.financial_years TO backup_user;


--
-- Name: TABLE fine_rules; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.fine_rules TO anon;
GRANT ALL ON TABLE public.fine_rules TO authenticated;
GRANT ALL ON TABLE public.fine_rules TO service_role;
GRANT ALL ON TABLE public.fine_rules TO PUBLIC;
GRANT SELECT ON TABLE public.fine_rules TO backup_user;


--
-- Name: TABLE gallery_images; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.gallery_images TO authenticated;
GRANT SELECT ON TABLE public.gallery_images TO anon;
GRANT SELECT ON TABLE public.gallery_images TO backup_user;


--
-- Name: TABLE grading_rules; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.grading_rules TO anon;
GRANT ALL ON TABLE public.grading_rules TO authenticated;
GRANT ALL ON TABLE public.grading_rules TO service_role;
GRANT SELECT ON TABLE public.grading_rules TO backup_user;


--
-- Name: TABLE grading_system; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.grading_system TO anon;
GRANT ALL ON TABLE public.grading_system TO authenticated;
GRANT ALL ON TABLE public.grading_system TO service_role;
GRANT SELECT ON TABLE public.grading_system TO backup_user;


--
-- Name: TABLE income_heads; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.income_heads TO anon;
GRANT ALL ON TABLE public.income_heads TO authenticated;
GRANT ALL ON TABLE public.income_heads TO service_role;
GRANT ALL ON TABLE public.income_heads TO PUBLIC;
GRANT SELECT ON TABLE public.income_heads TO backup_user;


--
-- Name: TABLE inventory_categories; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.inventory_categories TO anon;
GRANT ALL ON TABLE public.inventory_categories TO authenticated;
GRANT ALL ON TABLE public.inventory_categories TO service_role;
GRANT SELECT ON TABLE public.inventory_categories TO backup_user;


--
-- Name: TABLE inventory_issuance_items; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.inventory_issuance_items TO anon;
GRANT ALL ON TABLE public.inventory_issuance_items TO authenticated;
GRANT ALL ON TABLE public.inventory_issuance_items TO service_role;
GRANT SELECT ON TABLE public.inventory_issuance_items TO backup_user;


--
-- Name: TABLE inventory_issuances; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.inventory_issuances TO anon;
GRANT ALL ON TABLE public.inventory_issuances TO authenticated;
GRANT ALL ON TABLE public.inventory_issuances TO service_role;
GRANT SELECT ON TABLE public.inventory_issuances TO backup_user;


--
-- Name: TABLE inventory_items; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.inventory_items TO anon;
GRANT ALL ON TABLE public.inventory_items TO authenticated;
GRANT ALL ON TABLE public.inventory_items TO service_role;
GRANT SELECT ON TABLE public.inventory_items TO backup_user;


--
-- Name: TABLE inventory_purchase_items; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.inventory_purchase_items TO anon;
GRANT ALL ON TABLE public.inventory_purchase_items TO authenticated;
GRANT ALL ON TABLE public.inventory_purchase_items TO service_role;
GRANT SELECT ON TABLE public.inventory_purchase_items TO backup_user;


--
-- Name: TABLE inventory_purchases; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.inventory_purchases TO anon;
GRANT ALL ON TABLE public.inventory_purchases TO authenticated;
GRANT ALL ON TABLE public.inventory_purchases TO service_role;
GRANT SELECT ON TABLE public.inventory_purchases TO backup_user;


--
-- Name: TABLE inventory_sale_items; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.inventory_sale_items TO anon;
GRANT ALL ON TABLE public.inventory_sale_items TO authenticated;
GRANT ALL ON TABLE public.inventory_sale_items TO service_role;
GRANT SELECT ON TABLE public.inventory_sale_items TO backup_user;


--
-- Name: TABLE inventory_sales; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.inventory_sales TO anon;
GRANT ALL ON TABLE public.inventory_sales TO authenticated;
GRANT ALL ON TABLE public.inventory_sales TO service_role;
GRANT SELECT ON TABLE public.inventory_sales TO backup_user;


--
-- Name: TABLE inventory_stock_movements; Type: ACL; Schema: public; Owner: postgres
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.inventory_stock_movements TO service_role;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.inventory_stock_movements TO anon;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.inventory_stock_movements TO authenticated;
GRANT SELECT ON TABLE public.inventory_stock_movements TO backup_user;


--
-- Name: TABLE inventory_suppliers; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.inventory_suppliers TO anon;
GRANT ALL ON TABLE public.inventory_suppliers TO authenticated;
GRANT ALL ON TABLE public.inventory_suppliers TO service_role;
GRANT SELECT ON TABLE public.inventory_suppliers TO backup_user;


--
-- Name: TABLE inventory_transactions; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.inventory_transactions TO anon;
GRANT ALL ON TABLE public.inventory_transactions TO authenticated;
GRANT ALL ON TABLE public.inventory_transactions TO service_role;
GRANT ALL ON TABLE public.inventory_transactions TO PUBLIC;
GRANT SELECT ON TABLE public.inventory_transactions TO backup_user;


--
-- Name: TABLE journal_entries; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.journal_entries TO anon;
GRANT ALL ON TABLE public.journal_entries TO authenticated;
GRANT ALL ON TABLE public.journal_entries TO service_role;
GRANT SELECT ON TABLE public.journal_entries TO backup_user;


--
-- Name: TABLE landing_committee; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.landing_committee TO authenticated;
GRANT SELECT ON TABLE public.landing_committee TO anon;
GRANT SELECT ON TABLE public.landing_committee TO backup_user;


--
-- Name: TABLE landing_settings; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.landing_settings TO authenticated;
GRANT ALL ON TABLE public.landing_settings TO anon;
GRANT SELECT ON TABLE public.landing_settings TO backup_user;


--
-- Name: TABLE leave_balances; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.leave_balances TO anon;
GRANT ALL ON TABLE public.leave_balances TO authenticated;
GRANT ALL ON TABLE public.leave_balances TO service_role;
GRANT SELECT ON TABLE public.leave_balances TO backup_user;


--
-- Name: TABLE leave_categories; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.leave_categories TO anon;
GRANT ALL ON TABLE public.leave_categories TO authenticated;
GRANT ALL ON TABLE public.leave_categories TO service_role;
GRANT ALL ON TABLE public.leave_categories TO PUBLIC;
GRANT SELECT ON TABLE public.leave_categories TO backup_user;


--
-- Name: TABLE leaves; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.leaves TO anon;
GRANT ALL ON TABLE public.leaves TO authenticated;
GRANT ALL ON TABLE public.leaves TO service_role;
GRANT ALL ON TABLE public.leaves TO PUBLIC;
GRANT SELECT ON TABLE public.leaves TO backup_user;


--
-- Name: TABLE migration_log; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.migration_log TO anon;
GRANT ALL ON TABLE public.migration_log TO authenticated;
GRANT ALL ON TABLE public.migration_log TO service_role;
GRANT SELECT ON TABLE public.migration_log TO backup_user;


--
-- Name: TABLE notices; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.notices TO anon;
GRANT ALL ON TABLE public.notices TO authenticated;
GRANT ALL ON TABLE public.notices TO service_role;
GRANT SELECT ON TABLE public.notices TO backup_user;


--
-- Name: TABLE notification_history; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.notification_history TO anon;
GRANT ALL ON TABLE public.notification_history TO authenticated;
GRANT ALL ON TABLE public.notification_history TO service_role;
GRANT SELECT ON TABLE public.notification_history TO backup_user;


--
-- Name: TABLE notification_settings; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.notification_settings TO anon;
GRANT ALL ON TABLE public.notification_settings TO authenticated;
GRANT ALL ON TABLE public.notification_settings TO service_role;
GRANT ALL ON TABLE public.notification_settings TO PUBLIC;
GRANT SELECT ON TABLE public.notification_settings TO backup_user;


--
-- Name: TABLE notifications; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.notifications TO anon;
GRANT ALL ON TABLE public.notifications TO authenticated;
GRANT ALL ON TABLE public.notifications TO service_role;
GRANT ALL ON TABLE public.notifications TO PUBLIC;
GRANT SELECT ON TABLE public.notifications TO backup_user;


--
-- Name: TABLE organizations; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.organizations TO anon;
GRANT ALL ON TABLE public.organizations TO authenticated;
GRANT ALL ON TABLE public.organizations TO service_role;
GRANT ALL ON TABLE public.organizations TO PUBLIC;
GRANT SELECT ON TABLE public.organizations TO backup_user;


--
-- Name: TABLE payment_allocations; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.payment_allocations TO anon;
GRANT ALL ON TABLE public.payment_allocations TO authenticated;
GRANT ALL ON TABLE public.payment_allocations TO service_role;
GRANT SELECT ON TABLE public.payment_allocations TO backup_user;


--
-- Name: TABLE payment_refunds; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.payment_refunds TO anon;
GRANT ALL ON TABLE public.payment_refunds TO authenticated;
GRANT SELECT ON TABLE public.payment_refunds TO backup_user;


--
-- Name: TABLE pending_admissions; Type: ACL; Schema: public; Owner: postgres
--

GRANT INSERT ON TABLE public.pending_admissions TO anon;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.pending_admissions TO authenticated;
GRANT SELECT ON TABLE public.pending_admissions TO backup_user;


--
-- Name: TABLE pending_auth_creation; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.pending_auth_creation TO service_role;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.pending_auth_creation TO authenticated;
GRANT SELECT ON TABLE public.pending_auth_creation TO backup_user;


--
-- Name: TABLE products; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.products TO anon;
GRANT ALL ON TABLE public.products TO authenticated;
GRANT ALL ON TABLE public.products TO service_role;
GRANT ALL ON TABLE public.products TO PUBLIC;
GRANT SELECT ON TABLE public.products TO backup_user;


--
-- Name: TABLE profiles; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.profiles TO anon;
GRANT ALL ON TABLE public.profiles TO authenticated;
GRANT ALL ON TABLE public.profiles TO service_role;
GRANT ALL ON TABLE public.profiles TO PUBLIC;
GRANT SELECT ON TABLE public.profiles TO backup_user;


--
-- Name: TABLE questions; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.questions TO anon;
GRANT ALL ON TABLE public.questions TO authenticated;
GRANT ALL ON TABLE public.questions TO service_role;
GRANT ALL ON TABLE public.questions TO PUBLIC;
GRANT SELECT ON TABLE public.questions TO backup_user;


--
-- Name: TABLE result_publish_log; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.result_publish_log TO anon;
GRANT ALL ON TABLE public.result_publish_log TO authenticated;
GRANT ALL ON TABLE public.result_publish_log TO service_role;
GRANT SELECT ON TABLE public.result_publish_log TO backup_user;


--
-- Name: TABLE role_menu_permissions; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.role_menu_permissions TO authenticated;
GRANT ALL ON TABLE public.role_menu_permissions TO anon;
GRANT ALL ON TABLE public.role_menu_permissions TO service_role;
GRANT SELECT ON TABLE public.role_menu_permissions TO backup_user;


--
-- Name: TABLE roles; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.roles TO anon;
GRANT ALL ON TABLE public.roles TO authenticated;
GRANT ALL ON TABLE public.roles TO service_role;
GRANT SELECT ON TABLE public.roles TO backup_user;


--
-- Name: TABLE salary_advances; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.salary_advances TO anon;
GRANT ALL ON TABLE public.salary_advances TO authenticated;
GRANT ALL ON TABLE public.salary_advances TO service_role;
GRANT ALL ON TABLE public.salary_advances TO PUBLIC;
GRANT SELECT ON TABLE public.salary_advances TO backup_user;


--
-- Name: TABLE salary_balances; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.salary_balances TO anon;
GRANT ALL ON TABLE public.salary_balances TO authenticated;
GRANT ALL ON TABLE public.salary_balances TO service_role;
GRANT ALL ON TABLE public.salary_balances TO PUBLIC;
GRANT SELECT ON TABLE public.salary_balances TO backup_user;


--
-- Name: TABLE salary_increments; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.salary_increments TO anon;
GRANT ALL ON TABLE public.salary_increments TO authenticated;
GRANT ALL ON TABLE public.salary_increments TO service_role;
GRANT ALL ON TABLE public.salary_increments TO PUBLIC;
GRANT SELECT ON TABLE public.salary_increments TO backup_user;


--
-- Name: TABLE salary_notifications; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.salary_notifications TO anon;
GRANT ALL ON TABLE public.salary_notifications TO authenticated;
GRANT ALL ON TABLE public.salary_notifications TO service_role;
GRANT ALL ON TABLE public.salary_notifications TO PUBLIC;
GRANT SELECT ON TABLE public.salary_notifications TO backup_user;


--
-- Name: TABLE salary_payments; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.salary_payments TO anon;
GRANT ALL ON TABLE public.salary_payments TO authenticated;
GRANT ALL ON TABLE public.salary_payments TO service_role;
GRANT ALL ON TABLE public.salary_payments TO PUBLIC;
GRANT SELECT ON TABLE public.salary_payments TO backup_user;


--
-- Name: TABLE salary_promotions; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.salary_promotions TO anon;
GRANT ALL ON TABLE public.salary_promotions TO authenticated;
GRANT ALL ON TABLE public.salary_promotions TO service_role;
GRANT ALL ON TABLE public.salary_promotions TO PUBLIC;
GRANT SELECT ON TABLE public.salary_promotions TO backup_user;


--
-- Name: TABLE salary_version_history; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.salary_version_history TO anon;
GRANT ALL ON TABLE public.salary_version_history TO authenticated;
GRANT ALL ON TABLE public.salary_version_history TO service_role;
GRANT SELECT ON TABLE public.salary_version_history TO backup_user;


--
-- Name: TABLE scholarship_applications; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.scholarship_applications TO anon;
GRANT ALL ON TABLE public.scholarship_applications TO authenticated;
GRANT SELECT ON TABLE public.scholarship_applications TO backup_user;


--
-- Name: TABLE school_features; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.school_features TO authenticated;
GRANT SELECT ON TABLE public.school_features TO anon;
GRANT SELECT ON TABLE public.school_features TO backup_user;


--
-- Name: TABLE school_settings; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.school_settings TO anon;
GRANT ALL ON TABLE public.school_settings TO authenticated;
GRANT ALL ON TABLE public.school_settings TO service_role;
GRANT SELECT ON TABLE public.school_settings TO backup_user;


--
-- Name: SEQUENCE school_settings_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.school_settings_id_seq TO anon;
GRANT ALL ON SEQUENCE public.school_settings_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.school_settings_id_seq TO service_role;
GRANT SELECT ON SEQUENCE public.school_settings_id_seq TO backup_user;


--
-- Name: TABLE sibling_groups; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.sibling_groups TO anon;
GRANT ALL ON TABLE public.sibling_groups TO authenticated;
GRANT ALL ON TABLE public.sibling_groups TO service_role;
GRANT SELECT ON TABLE public.sibling_groups TO backup_user;


--
-- Name: TABLE staff_attendance; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.staff_attendance TO anon;
GRANT ALL ON TABLE public.staff_attendance TO authenticated;
GRANT ALL ON TABLE public.staff_attendance TO service_role;
GRANT ALL ON TABLE public.staff_attendance TO PUBLIC;
GRANT SELECT ON TABLE public.staff_attendance TO backup_user;


--
-- Name: TABLE student_attendance; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.student_attendance TO anon;
GRANT ALL ON TABLE public.student_attendance TO authenticated;
GRANT ALL ON TABLE public.student_attendance TO service_role;
GRANT ALL ON TABLE public.student_attendance TO PUBLIC;
GRANT SELECT ON TABLE public.student_attendance TO backup_user;


--
-- Name: TABLE student_enrollments; Type: ACL; Schema: public; Owner: postgres
--

GRANT SELECT ON TABLE public.student_enrollments TO backup_user;


--
-- Name: TABLE student_fee_advance; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.student_fee_advance TO anon;
GRANT ALL ON TABLE public.student_fee_advance TO authenticated;
GRANT ALL ON TABLE public.student_fee_advance TO service_role;
GRANT SELECT ON TABLE public.student_fee_advance TO backup_user;


--
-- Name: TABLE student_fee_dues; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.student_fee_dues TO anon;
GRANT ALL ON TABLE public.student_fee_dues TO authenticated;
GRANT SELECT ON TABLE public.student_fee_dues TO service_role;
GRANT SELECT ON TABLE public.student_fee_dues TO backup_user;


--
-- Name: TABLE student_leave_attachments; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.student_leave_attachments TO anon;
GRANT ALL ON TABLE public.student_leave_attachments TO authenticated;
GRANT ALL ON TABLE public.student_leave_attachments TO service_role;
GRANT SELECT ON TABLE public.student_leave_attachments TO backup_user;


--
-- Name: TABLE student_leaves; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.student_leaves TO anon;
GRANT ALL ON TABLE public.student_leaves TO authenticated;
GRANT ALL ON TABLE public.student_leaves TO service_role;
GRANT SELECT ON TABLE public.student_leaves TO backup_user;


--
-- Name: TABLE student_marks_new; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.student_marks_new TO anon;
GRANT ALL ON TABLE public.student_marks_new TO authenticated;
GRANT ALL ON TABLE public.student_marks_new TO service_role;
GRANT SELECT ON TABLE public.student_marks_new TO backup_user;


--
-- Name: TABLE student_overview; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.student_overview TO authenticated;
GRANT ALL ON TABLE public.student_overview TO anon;
GRANT ALL ON TABLE public.student_overview TO service_role;
GRANT SELECT ON TABLE public.student_overview TO backup_user;


--
-- Name: TABLE student_siblings; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.student_siblings TO anon;
GRANT ALL ON TABLE public.student_siblings TO authenticated;
GRANT ALL ON TABLE public.student_siblings TO service_role;
GRANT SELECT ON TABLE public.student_siblings TO backup_user;


--
-- Name: TABLE subjects; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.subjects TO anon;
GRANT ALL ON TABLE public.subjects TO authenticated;
GRANT ALL ON TABLE public.subjects TO service_role;
GRANT ALL ON TABLE public.subjects TO PUBLIC;
GRANT SELECT ON TABLE public.subjects TO backup_user;


--
-- Name: TABLE teacher_profiles; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.teacher_profiles TO anon;
GRANT ALL ON TABLE public.teacher_profiles TO authenticated;
GRANT ALL ON TABLE public.teacher_profiles TO service_role;
GRANT SELECT ON TABLE public.teacher_profiles TO backup_user;


--
-- Name: SEQUENCE teacher_profiles_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.teacher_profiles_id_seq TO anon;
GRANT ALL ON SEQUENCE public.teacher_profiles_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.teacher_profiles_id_seq TO service_role;
GRANT SELECT ON SEQUENCE public.teacher_profiles_id_seq TO backup_user;


--
-- Name: TABLE v_due_summary; Type: ACL; Schema: public; Owner: postgres
--

GRANT SELECT ON TABLE public.v_due_summary TO anon;
GRANT SELECT ON TABLE public.v_due_summary TO authenticated;
GRANT SELECT ON TABLE public.v_due_summary TO service_role;
GRANT SELECT ON TABLE public.v_due_summary TO backup_user;


--
-- Name: TABLE v_fee_dashboard; Type: ACL; Schema: public; Owner: postgres
--

GRANT SELECT ON TABLE public.v_fee_dashboard TO anon;
GRANT SELECT ON TABLE public.v_fee_dashboard TO authenticated;
GRANT SELECT ON TABLE public.v_fee_dashboard TO service_role;
GRANT SELECT ON TABLE public.v_fee_dashboard TO backup_user;


--
-- Name: TABLE v_fee_dashboard_stats; Type: ACL; Schema: public; Owner: postgres
--

GRANT SELECT ON TABLE public.v_fee_dashboard_stats TO anon;
GRANT SELECT ON TABLE public.v_fee_dashboard_stats TO authenticated;
GRANT SELECT ON TABLE public.v_fee_dashboard_stats TO service_role;
GRANT SELECT ON TABLE public.v_fee_dashboard_stats TO backup_user;


--
-- Name: TABLE v_invoice_dashboard; Type: ACL; Schema: public; Owner: postgres
--

GRANT SELECT ON TABLE public.v_invoice_dashboard TO anon;
GRANT SELECT ON TABLE public.v_invoice_dashboard TO authenticated;
GRANT SELECT ON TABLE public.v_invoice_dashboard TO service_role;
GRANT SELECT ON TABLE public.v_invoice_dashboard TO backup_user;


--
-- Name: TABLE v_monthly_invoice; Type: ACL; Schema: public; Owner: postgres
--

GRANT SELECT ON TABLE public.v_monthly_invoice TO anon;
GRANT SELECT ON TABLE public.v_monthly_invoice TO authenticated;
GRANT SELECT ON TABLE public.v_monthly_invoice TO service_role;
GRANT SELECT ON TABLE public.v_monthly_invoice TO backup_user;


--
-- Name: TABLE v_payment_allocation_details; Type: ACL; Schema: public; Owner: postgres
--

GRANT SELECT ON TABLE public.v_payment_allocation_details TO anon;
GRANT SELECT ON TABLE public.v_payment_allocation_details TO authenticated;
GRANT SELECT ON TABLE public.v_payment_allocation_details TO service_role;
GRANT SELECT ON TABLE public.v_payment_allocation_details TO backup_user;


--
-- Name: TABLE v_payment_receipt; Type: ACL; Schema: public; Owner: postgres
--

GRANT SELECT ON TABLE public.v_payment_receipt TO anon;
GRANT SELECT ON TABLE public.v_payment_receipt TO authenticated;
GRANT SELECT ON TABLE public.v_payment_receipt TO service_role;
GRANT SELECT ON TABLE public.v_payment_receipt TO backup_user;


--
-- Name: TABLE v_staff_salaries; Type: ACL; Schema: public; Owner: postgres
--

GRANT SELECT ON TABLE public.v_staff_salaries TO anon;
GRANT SELECT ON TABLE public.v_staff_salaries TO authenticated;
GRANT SELECT ON TABLE public.v_staff_salaries TO service_role;
GRANT SELECT ON TABLE public.v_staff_salaries TO backup_user;


--
-- Name: TABLE v_student_advance_balance; Type: ACL; Schema: public; Owner: postgres
--

GRANT SELECT ON TABLE public.v_student_advance_balance TO anon;
GRANT SELECT ON TABLE public.v_student_advance_balance TO authenticated;
GRANT SELECT ON TABLE public.v_student_advance_balance TO service_role;
GRANT SELECT ON TABLE public.v_student_advance_balance TO backup_user;


--
-- Name: TABLE v_student_due_summary; Type: ACL; Schema: public; Owner: postgres
--

GRANT SELECT ON TABLE public.v_student_due_summary TO anon;
GRANT SELECT ON TABLE public.v_student_due_summary TO authenticated;
GRANT SELECT ON TABLE public.v_student_due_summary TO service_role;
GRANT SELECT ON TABLE public.v_student_due_summary TO backup_user;


--
-- Name: TABLE v_student_due_with_carry_forward; Type: ACL; Schema: public; Owner: postgres
--

GRANT SELECT ON TABLE public.v_student_due_with_carry_forward TO anon;
GRANT SELECT ON TABLE public.v_student_due_with_carry_forward TO authenticated;
GRANT SELECT ON TABLE public.v_student_due_with_carry_forward TO service_role;
GRANT SELECT ON TABLE public.v_student_due_with_carry_forward TO backup_user;


--
-- Name: TABLE vouchers; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.vouchers TO anon;
GRANT ALL ON TABLE public.vouchers TO authenticated;
GRANT ALL ON TABLE public.vouchers TO service_role;
GRANT SELECT ON TABLE public.vouchers TO backup_user;


--
-- Name: TABLE year_rollover_log; Type: ACL; Schema: public; Owner: postgres
--

GRANT SELECT ON TABLE public.year_rollover_log TO backup_user;


--
-- PostgreSQL database dump complete
--

\unrestrict l5YgpXxZDWh8nFPNNPdaK8YVcKQLM3wyW8vJcRtjYKEwY7g9SQvobUh2jUReP9t

