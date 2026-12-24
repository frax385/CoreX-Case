import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), { status, headers: { ...corsHeaders, "Content-Type": "application/json" } });
}

function secretKeyList(...names: string[]) {
  for (const name of names) {
    const raw = Deno.env.get(name);
    if (!raw) continue;
    try {
      const parsed = JSON.parse(raw);
      if (Array.isArray(parsed)) return parsed.find((v) => typeof v === "string" && v);
    } catch {
      if (raw.trim()) return raw.trim();
    }
  }
  return null;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const publishableKey = secretKeyList("SUPABASE_PUBLISHABLE_KEYS", "SUPABASE_ANON_KEY")
    ?? secretKeyList("SUPABASE_SECRET_KEYS", "SUPABASE_SERVICE_ROLE_KEY");
  const adminKey = secretKeyList("SUPABASE_SECRET_KEYS", "SUPABASE_SERVICE_ROLE_KEY") ?? publishableKey;
  if (!supabaseUrl || !publishableKey || !adminKey) return json({ error: "Server configuration missing" }, 500);

  const authHeader = req.headers.get("Authorization") ?? "";
  if (!authHeader.startsWith("Bearer ")) return json({ error: "Missing authorization" }, 401);

  const supabase = createClient(supabaseUrl, publishableKey, {
    global: { headers: { Authorization: authHeader } },
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const supabaseAdmin = createClient(supabaseUrl, adminKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  const { data: authData, error: authError } = await supabase.auth.getUser();
  if (authError || !authData.user) return json({ error: "Unauthorized" }, 401);
  const userId = authData.user.id;

  const { data: wallet, error: walletError } = await supabase
    .from("wallets").select("*").eq("user_id", userId).single();
  if (walletError || !wallet) return json({ error: "Wallet not found" }, 404);
  if (wallet.is_banned) return json({ error: "Account banned" }, 403);
  if (wallet.coins < 100) return json({ error: "Insufficient coins" }, 400);

  const roll = Math.random() * 100;
  let rarity = "Common";
  let baseValue = 35;
  let xp = 25;
  if (roll < 0.5) { rarity = "Glitch"; baseValue = 5000; xp = 275; }
  else if (roll < 4) { rarity = "Mythic"; baseValue = 1200; xp = 125; }
  else if (roll < 18) { rarity = "Epic"; baseValue = 350; xp = 65; }
  else if (roll < 50) { rarity = "Rare"; baseValue = 110; xp = 40; }

  const { error: debitError } = await supabaseAdmin
    .from("wallets").update({ coins: wallet.coins - 100, crates_opened: wallet.crates_opened + 1 })
    .eq("user_id", userId);
  if (debitError) return json({ error: "Crate debit failed" }, 500);

  let name = "Dust Cache";
  let lore = "Recovered from an anonymous COREX terminal.";
  let itemType = "collectible";
  let powerVal = 0;

  if (rarity === "Common" || rarity === "Rare") {
    const salvage = [
      { name: "Broken Cache", rarity, lore: "A low-grade encrypted container.", itemType: "collectible", baseValue, powerVal: 0 },
      { name: "Coin Fragment", rarity, lore: "Trade residue compressed into usable credit.", itemType: "coin_pack", baseValue, powerVal: rarity === "Rare" ? 75 : 40 },
      { name: "Signal Shard", rarity, lore: "It briefly flickers when no one is watching.", itemType: "collectible", baseValue, powerVal: 0 },
    ];
    const choice = salvage[Math.floor(Math.random() * salvage.length)];
    name = choice.name; lore = choice.lore; itemType = choice.itemType; powerVal = choice.powerVal;
  } else {
    const aiKey = Deno.env.get("AI_API_KEY");
    if (aiKey) {
      try {
        const controller = new AbortController();
        const timeout = setTimeout(() => controller.abort(), 7000);
        const aiResponse = await fetch("https://api.groq.com/openai/v1/chat/completions", {
          method: "POST",
          signal: controller.signal,
          headers: { "Authorization": `Bearer ${aiKey}`, "Content-Type": "application/json" },
          body: JSON.stringify({
            model: "llama-3.1-8b-instant", response_format: { type: "json_object" }, temperature: 0.8,
            messages: [{ role: "system", content: "Return JSON only with keys name and lore. Name <= 42 chars, lore <= 180 chars. Create an original terminal sci-fi loot item." },
              { role: "user", content: `Create a ${rarity} rarity item for a red-black cyberpunk crate game.` }]
          }),
        });
        clearTimeout(timeout);
        if (aiResponse.ok) {
          const ai = await aiResponse.json();
          const parsed = JSON.parse(ai.choices?.[0]?.message?.content ?? "{}");
          if (typeof parsed.name === "string" && parsed.name.trim()) name = parsed.name.trim().slice(0, 42);
          if (typeof parsed.lore === "string" && parsed.lore.trim()) lore = parsed.lore.trim().slice(0, 180);
        }
      } catch { /* deterministic fallback below */ }
    }
    if (name === "Dust Cache") {
      const fallbacks: Record<string, [string, string]> = {
        Epic: ["Redline Relic", "A forbidden relic humming beneath the terminal glass."],
        Mythic: ["Crown of Static", "Recovered from a system that should not have remembered you."],
        Glitch: ["[UNBOUND] NULL SIGIL", "The inventory cannot decide whether this item existed."],
      };
      [name, lore] = fallbacks[rarity];
    }
  }

  const { data: serialRows, error: serialError } = await supabaseAdmin
    .from("items").select("serial_num").eq("owner_id", userId).order("serial_num", { ascending: false }).limit(1);
  const serialNum = serialError ? 1 : ((serialRows?.[0]?.serial_num ?? 0) + 1);

  const { data: item, error: itemError } = await supabaseAdmin.from("items").insert({
    owner_id: userId, name, rarity, serial_num: serialNum, lore,
    base_value: baseValue, item_type: itemType, power_val: powerVal, is_listed: false,
  }).select("*").single();

  if (itemError || !item) {
    await supabaseAdmin.from("wallets").update({ coins: wallet.coins, crates_opened: wallet.crates_opened }).eq("user_id", userId);
    return json({ error: "Crate item could not be minted" }, 500);
  }

  const { data: progression, error: xpError } = await supabase.rpc("award_crate_xp", {
    p_user_id: userId, p_xp_gain: xp,
  });
  if (xpError) {
    await supabaseAdmin.from("items").delete().eq("id", item.id);
    await supabaseAdmin.from("wallets").update({ coins: wallet.coins, crates_opened: wallet.crates_opened }).eq("user_id", userId);
    return json({ error: "XP award failed" }, 500);
  }

  if (rarity === "Epic" || rarity === "Mythic" || rarity === "Glitch") {
    await supabaseAdmin.from("live_feed").insert({
      message: `${wallet.username} opened ${rarity.toUpperCase()} // ${name}`,
      highlight: true,
    });
  }

  const prog = Array.isArray(progression) ? progression[0] : progression;
  return json({ item, xpGained: xp, progression: prog ?? null });
});
