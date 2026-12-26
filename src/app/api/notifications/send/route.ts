import { createClient } from '@/lib/supabase/server'
import { NextRequest, NextResponse } from 'next/server'

export async function POST(request: NextRequest) {
  try {
    const body = await request.json()
    const {
      type,
      title,
      message,
      recipientType,
      recipientId: recipientIdFromBody,
      recipient_id: recipientIdFromColumn,
    } = body
    const recipientId = recipientIdFromBody ?? recipientIdFromColumn ?? null

    if (!title || !message) {
      return NextResponse.json(
        { error: 'Title and message required' },
        { status: 400 }
      )
    }

    const supabase = await createClient()
    
    const { data, error } = await supabase
      .from('notifications')
      .insert({
        type,
        title,
        message,
        recipient_type: recipientType,
        recipient_id: recipientId,
        sent_at: new Date().toISOString(),
        channel: type === 'sms' || type === 'whatsapp' || type === 'email' ? type : 'general',
      })
      .select()
      .single()

    if (error) {
      console.error('Database error:', error)
      return NextResponse.json({ error: error.message }, { status: 500 })
    }

    return NextResponse.json({ success: true, data })
  } catch (err) {
    console.error('API error:', err)
    return NextResponse.json(
      { error: err instanceof Error ? err.message : 'Unknown error' },
      { status: 500 }
    )
  }
}