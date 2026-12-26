import { NextRequest, NextResponse } from "next/server"
import { createClient } from "@/lib/supabase/server"
import { normalizeBdPhone } from "@/lib/api/notification-service"

const SMS_ENDPOINT = "https://api.sms.net.bd/sendsms"
const BATCH_SIZE = 50
const STUDENT_PAGE_SIZE = 1000

interface StudentContact {
  whatsapp: string | null
  fathers_contact: string | null
  mothers_contact: string | null
  contact: string | null
}

function getStudentPhone(student: StudentContact): string | null {
  const candidates = [
    student.whatsapp,
    student.fathers_contact,
    student.mothers_contact,
    student.contact,
  ]

  for (const candidate of candidates) {
    if (!candidate) continue
    const normalized = normalizeBdPhone(candidate)
    if (normalized) return normalized
  }

  return null
}

export async function POST(request: NextRequest) {
  try {
    const supabase = await createClient()
    const { data: { user }, error: authError } = await supabase.auth.getUser()

    if (authError || !user) {
      return NextResponse.json({ error: "Unauthorized" }, { status: 401 })
    }

    const { data: profile } = await supabase
      .from("profiles")
      .select("role")
      .eq("id", user.id)
      .single()

    if (profile?.role !== "admin") {
      return NextResponse.json({ error: "Unauthorized" }, { status: 401 })
    }

    const body = await request.json()
    const message = typeof body?.message === "string" ? body.message.trim() : ""

    if (!message) {
      return NextResponse.json({ error: "Message is required" }, { status: 400 })
    }

    const apiKey = process.env.SMSNETBD_API_KEY
    if (!apiKey) {
      return NextResponse.json({ error: "SMS gateway is not configured" }, { status: 500 })
    }

    const students: StudentContact[] = []
    let from = 0

    while (true) {
      const { data, error } = await supabase
        .from("students")
        .select("whatsapp, fathers_contact, mothers_contact, contact")
        .eq("status", "active")
        .range(from, from + STUDENT_PAGE_SIZE - 1)

      if (error) {
        console.error("Failed to fetch students:", error)
        return NextResponse.json({ error: "Failed to fetch students" }, { status: 500 })
      }

      if (!data || data.length === 0) break

      students.push(...data)

      if (data.length < STUDENT_PAGE_SIZE) break
      from += STUDENT_PAGE_SIZE
    }

    const uniquePhones = Array.from(
      new Set(
        students
          .map((student) => getStudentPhone(student))
          .filter((phone): phone is string => Boolean(phone))
      )
    )

    let sent = 0
    let failed = 0

    for (let index = 0; index < uniquePhones.length; index += BATCH_SIZE) {
      const batch = uniquePhones.slice(index, index + BATCH_SIZE)

      const response = await fetch(SMS_ENDPOINT, {
        method: "POST",
        headers: {
          "Content-Type": "application/x-www-form-urlencoded",
        },
        body: new URLSearchParams({
          api_key: apiKey,
          msg: message,
          to: batch.join(","),
        }),
      })

      const data = await response.json().catch(() => null)
      const batchSucceeded = response.ok && Boolean(data) && data.error === 0

      const { error: historyError } = await supabase.from("notification_history").insert({
        student_id: null,
        guardian_name: "Bulk",
        channel: "sms",
        message,
        status: batchSucceeded ? "sent" : "failed",
      })

      if (historyError) {
        console.error("Failed to save bulk SMS history:", historyError)
      }

      if (batchSucceeded) {
        sent += batch.length
      } else {
        failed += batch.length
      }
    }

    return NextResponse.json({ success: true, sent, failed })
  } catch (error) {
    console.error("Bulk SMS API Error:", error)
    return NextResponse.json({ error: "Failed to send bulk SMS" }, { status: 500 })
  }
}