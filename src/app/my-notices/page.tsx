"use client"

import { useEffect, useState } from "react"
import { CalendarDays, Loader2, Megaphone, Pin } from "lucide-react"
import { Card, CardContent } from "@/components/ui/card"
import { Badge } from "@/components/ui/badge"
import { ResponsiveLayout } from "@/components/layout/responsive-layout"
import { createClient } from "@/lib/supabase/client"
import { formatDate } from "@/lib/utils"

interface Notice {
  id: string
  title: string
  content: string
  type: string
  pinned: boolean
  created_at: string
}

const typeColors: Record<string, string> = {
  general: "bg-blue-100 text-blue-700",
  holiday: "bg-purple-100 text-purple-700",
  event: "bg-green-100 text-green-700",
  urgent: "bg-red-100 text-red-700",
}

export default function MyNoticesPage() {
  const [notices, setNotices] = useState<Notice[]>([])
  const [loading, setLoading] = useState(true)

  useEffect(() => {
    let active = true

    async function loadNotices() {
      try {
        const supabase = createClient()
        const { data, error } = await supabase
          .from("notices")
          .select("id, title, content, type, pinned, created_at")
          .order("pinned", { ascending: false })
          .order("created_at", { ascending: false })

        if (error) throw error
        if (active) setNotices(data || [])
      } catch (error) {
        console.error("Failed to load notices:", error)
        if (active) setNotices([])
      } finally {
        if (active) setLoading(false)
      }
    }

    loadNotices()

    return () => {
      active = false
    }
  }, [])

  return (
    <ResponsiveLayout>
      <div className="mx-auto max-w-4xl space-y-6 p-4 md:p-6">
        <div className="flex flex-col gap-2">
          <h1 className="text-2xl font-bold font-heading md:text-3xl">নোটিশ বোর্ড</h1>
          <p className="text-text-muted">বিদ্যালয়ের সব আপডেট এক জায়গায়</p>
        </div>

        {loading ? (
          <div className="flex h-64 items-center justify-center">
            <Loader2 className="h-8 w-8 animate-spin text-primary" />
          </div>
        ) : notices.length === 0 ? (
          <Card>
            <CardContent className="flex flex-col items-center justify-center p-12 text-center">
              <Megaphone className="mb-3 h-10 w-10 text-text-muted" />
              <p className="text-text-muted">কোনো নোটিশ নেই</p>
            </CardContent>
          </Card>
        ) : (
          <div className="space-y-4">
            {notices.map((notice) => (
              <Card
                key={notice.id}
                className={`border-border/60 shadow-sm ${notice.pinned ? "border-primary" : ""}`}
              >
                <CardContent className="p-5 md:p-6">
                  <div className="mb-3 flex flex-wrap items-center gap-2">
                    <Badge className={typeColors[notice.type] || typeColors.general}>
                      {notice.type}
                    </Badge>
                    {notice.pinned && (
                      <span className="inline-flex items-center gap-1 text-xs font-medium text-primary">
                        <Pin className="h-3.5 w-3.5" />
                        পিন করা
                      </span>
                    )}
                  </div>

                  <h2 className="mb-2 text-lg font-semibold md:text-xl">{notice.title}</h2>
                  <p className="whitespace-pre-line text-text-muted">{notice.content}</p>

                  <div className="mt-4 flex items-center gap-2 text-sm text-text-muted">
                    <CalendarDays className="h-4 w-4" />
                    {formatDate(notice.created_at)}
                  </div>
                </CardContent>
              </Card>
            ))}
          </div>
        )}
      </div>
    </ResponsiveLayout>
  )
}