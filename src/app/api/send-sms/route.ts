import { NextRequest, NextResponse } from "next/server"
import { createClient } from "@/lib/supabase/server"
import { normalizeBdPhone } from "@/lib/api/notification-service"

const SMS_ENDPOINT = "https://api.sms.net.bd/sendsms"
const BALANCE_ENDPOINT = "https://api.sms.net.bd/user/balance/"

export async function POST(request: NextRequest) {
  try {
    const supabase = await createClient()
    const { data: { user }, error: authError } = await supabase.auth.getUser()

    if (authError || !user) {
      return NextResponse.json({ error: "Unauthorized" }, { status: 401 })
    }

    const body = await request.json()
    const rawRecipients = body?.to
    const message = body?.message

    if (
      !message ||
      (Array.isArray(rawRecipients) ? rawRecipients.length === 0 : !rawRecipients)
    ) {
      return NextResponse.json({ error: "Phone number and message are required" }, { status: 400 })
    }

    const recipients = (Array.isArray(rawRecipients)
      ? rawRecipients
      : String(rawRecipients).split(",")
    )
      .map((item: unknown) => String(item).trim())
      .filter(Boolean)

    if (recipients.length === 0) {
      return NextResponse.json({ error: "Phone number and message are required" }, { status: 400 })
    }

    const normalizedRecipients = recipients
      .map((r: string) => normalizeBdPhone(r))
      .filter((r): r is string => r !== null)
    const uniqueRecipients = Array.from(new Set(normalizedRecipients))

    if (uniqueRecipients.length === 0) {
      return NextResponse.json({ error: "No valid phone numbers" }, { status: 400 })
    }

    const apiKey = process.env.SMSNETBD_API_KEY
    if (!apiKey) {
      return NextResponse.json({ error: "SMS gateway is not configured" }, { status: 500 })
    }

    const response = await fetch(SMS_ENDPOINT, {
      method: "POST",
      headers: {
        "Content-Type": "application/x-www-form-urlencoded",
      },
      body: new URLSearchParams({
        api_key: apiKey,
        msg: message,
        to: uniqueRecipients.join(","),
      }),
    })

    const data = await response.json().catch(() => null)

    if (!response.ok || !data || data.error !== 0) {
      return NextResponse.json({ error: data?.msg || "SMS send failed" }, { status: 500 })
    }

    return NextResponse.json({ success: true, data })
  } catch (error) {
    console.error("Alpha SMS API Error:", error)
    return NextResponse.json({ error: "Failed to send SMS" }, { status: 500 })
  }
}

export async function GET() {
  try {
    const supabase = await createClient()
    const { data: { user }, error: authError } = await supabase.auth.getUser()

    if (authError || !user) {
      return NextResponse.json({ error: "Unauthorized" }, { status: 401 })
    }

    const apiKey = process.env.SMSNETBD_API_KEY
    if (!apiKey) {
      return NextResponse.json({ error: "SMS gateway is not configured" }, { status: 500 })
    }

    const response = await fetch(`${BALANCE_ENDPOINT}?api_key=${encodeURIComponent(apiKey)}`)
    const data = await response.json().catch(() => null)

    if (!response.ok || !data) {
      return NextResponse.json({ error: "Failed to fetch SMS balance" }, { status: 500 })
    }

    return NextResponse.json(data)
  } catch (error) {
    console.error("Alpha SMS Balance Error:", error)
    return NextResponse.json({ error: "Failed to fetch SMS balance" }, { status: 500 })
  }
}