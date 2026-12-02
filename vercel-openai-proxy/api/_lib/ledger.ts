import { enforceFastDetailsBudget, fastDetailsEnabled } from './fast-details-experiment';
import { Pool, PoolClient } from "pg";
import { createHmac, randomUUID } from "node:crypto";
import { estimate, lunaFastPricingVersion, pricingVersion, reservation, Usage } from "./pricing";
import { modelIdentity, ProcessingModel, summaryModelPolicy } from "./model-policy";
import { outputTokenLimit } from './output-policy';
import type { ResponseDiagnostics } from './response-diagnostics';

let pool: Pool | undefined;
export function database(): Pool {
  if (!process.env.DATABASE_URL) throw new Error("database_unavailable");
  return pool ??= new Pool({ connectionString: process.env.DATABASE_URL, max: 3,
    connectionTimeoutMillis: 5000, idleTimeoutMillis: 10000, statement_timeout: 10000 });
}
export async function transaction<T>(work: (client: PoolClient) => Promise<T>): Promise<T> {
  const client = await database().connect();
  try { await client.query("BEGIN"); const value = await work(client); await client.query("COMMIT"); return value; }
  catch (error) { await client.query("ROLLBACK"); throw error; }
  finally { client.release(); }
}
/** PostgreSQL JSONB rejects NUL and unpaired UTF-16 surrogates in text. */
export function jsonbPayload(value: unknown): string {
  return JSON.stringify(value, (_, field) =>
    typeof field === "string" ? field.replace(/[\u0000\uD800-\uDFFF]/gu, " ") : field);
}
export const stages = new Set(["extraction", "classification", "checking", "duplicates",
  "overview_condense", "overview", "condition-synthesis", "condition-context-recovery", "condition-verification", "whole-history-generation", "whole-history-overview", "whole-history-unit-extraction", "whole-history-unit-verification"]);
export type WorkloadType='initial'|'incremental'|'retry'|'development'|'unknown';
export function workloadType(value:unknown):WorkloadType {
  return ['initial','incremental','retry','development'].includes(String(value))?value as WorkloadType:'unknown';
}
export type Payload = { stage: string; instructions: string; input: string; response_format: Record<string, unknown>;workload_type?:WorkloadType; summaryOutputRecovery?: true };
export function validatePayload(value: unknown, experimental = false): Payload {
  const p = value as Payload;
  if (!p || !stages.has(p.stage) || typeof p.instructions !== "string" || typeof p.input !== "string" ||
      !p.response_format || !["json_schema","json_object"].includes(String(p.response_format.type)) ||
      Buffer.byteLength(JSON.stringify(p)) > (String(p.stage).startsWith('whole-history-') ? 2_000_000 : 200_000)) throw new Error("invalid_request");
  if (p.instructions.startsWith('Pipeline: fast-details-') && !p.instructions.startsWith('Pipeline: fast-details-v2.2\n') && !experimental && !fastDetailsEnabled()) throw new Error('fast_experiment_disabled');
  const schema = p.response_format.json_schema as Record<string, unknown>;
  if (p.response_format.type === "json_schema" &&
      (!schema || typeof schema.name !== "string" || !schema.schema || schema.strict !== true)) throw new Error("invalid_schema");
  return { stage: p.stage, instructions: p.instructions, input: p.input, response_format: p.response_format,
    ...(p.workload_type?{workload_type:workloadType(p.workload_type)}:{}) };
}
function canonical(value: unknown): string {
  if (Array.isArray(value)) return `[${value.map(canonical).join(",")}]`;
  if (value && typeof value === "object") return `{${Object.entries(value).sort(([a],[b]) => a.localeCompare(b))
    .map(([key,val]) => `${JSON.stringify(key)}:${canonical(val)}`).join(",")}}`;
  return JSON.stringify(value);
}
export function requestHash(owner: string, payload: Payload, model: ProcessingModel = 'gpt-4o-mini', effort = 'low'): string {
  const secret = process.env.AI_DEDUPE_SECRET;
  if (!secret) throw new Error("dedupe_secret_unavailable");
  const {workload_type,...clinicalRequest}=payload;
  const limit = outputTokenLimit(model, payload.stage, payload.summaryOutputRecovery);
  const identity = limit === 6000 ? modelIdentity(model, effort) : [modelIdentity(model, effort), `output-${limit}-v1`];
  return createHmac("sha256", secret).update(canonical([owner, "durable-v1", identity, clinicalRequest])).digest("hex");
}
export async function submit(owner: string, payload: Payload) {
  const {model,effort}=summaryModelPolicy(payload.stage);
  return transaction(db => submitWithinTransaction(db,owner,payload,process.env.AI_BUDGET_ID,model,effort));
}
// Only an explicit client retry may regenerate an expired direct result.
// Owner, payload identity, completion and expiry are checked before reserving.
export async function retryExpiredResult(owner:string,payload:Payload,expiredID:unknown) {
  if(typeof expiredID!=='string' || !/^[0-9a-f-]{36}$/i.test(expiredID)) throw new Error('invalid_request');
  const {model,effort}=summaryModelPolicy(payload.stage),base=requestHash(owner,payload,model,effort);
  return transaction(async db=>{
    const old=(await db.query("SELECT j.state,j.request_hash,EXISTS(SELECT 1 FROM ai_payloads p WHERE p.job_id=j.id AND p.expires_at>now() AND jsonb_typeof(p.result->'output')='string') AS available FROM ai_jobs j WHERE j.id=$1 AND j.owner=$2",[expiredID,owner])).rows[0];
    if(!old || old.state!=='completed' || old.available ||
      !(old.request_hash===base || old.request_hash.startsWith(base+':explicit-expired:'))) throw new Error('invalid_request');
    return submitWithinTransaction(db,owner,payload,process.env.AI_BUDGET_ID,model,effort,'explicit-expired');
  });
}

// Allows a workflow checkpoint and its budgeted step to be committed together.
export async function submitWithinTransaction(db: PoolClient, owner: string, payload: Payload, budgetID = process.env.AI_BUDGET_ID, model: ProcessingModel = 'gpt-4o-mini', effort = 'low', reuseScope?: string, retryAttempt?: string, serviceTier: "default" | "fast" = "default") {
  if (retryAttempt !== undefined && (!reuseScope || !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(retryAttempt))) throw new Error('invalid_request');
  const jobPricingVersion = serviceTier === "fast" ? lunaFastPricingVersion : pricingVersion;
  if (serviceTier === "fast" && model !== "gpt-6-luna") throw Error("price_unavailable");
  let hash = requestHash(owner, payload, model, effort);
  if (serviceTier === "fast") hash += ":luna-fast-v1";
  if (!budgetID) throw new Error("budget_unavailable");
    // Lock global budget before checking dedupe: submissions across all users serialize safely.
    const budget = (await db.query("SELECT * FROM ai_budgets WHERE id=$1 FOR UPDATE", [budgetID])).rows[0];
    if (!budget) throw new Error("budget_unavailable");
    let prior = (await db.query("SELECT id,state FROM ai_jobs WHERE owner=$1 AND request_hash=$2", [owner, hash])).rows[0];
    // Completed job metadata outlives its clinical result. A parent may replace
    // an unavailable result. Uncertain calls need a separate, explicit attempt;
    // running calls always retain their existing identity.
    // Chain from the expired job identity: concurrent retries select one replacement,
    // including when an earlier replacement has itself expired.
    let retriedUncertain = false;
    while (prior && reuseScope) {
      if (prior.state === 'uncertain' && retryAttempt && !retriedUncertain) {
        // One explicitly approved attempt gets one replacement. Repeated uploads,
        // polling, and a second uncertain outcome reuse that same replacement.
        hash += ':explicit-uncertain:' + retryAttempt + ':' + prior.id;
        retriedUncertain = true;
      } else if (prior.state === 'completed' &&
        !(await db.query("SELECT 1 FROM ai_payloads WHERE job_id=$1 AND expires_at>now() AND jsonb_typeof(result->'output')='string'", [prior.id])).rows.length) {
        hash += ':' + reuseScope + ':' + prior.id;
      } else break;
      prior = (await db.query('SELECT id,state FROM ai_jobs WHERE owner=$1 AND request_hash=$2', [owner, hash])).rows[0];
    }
    if (prior) return {...prior,reused:true};
    const reserve = reservation(model, outputTokenLimit(model, payload.stage, payload.summaryOutputRecovery), jobPricingVersion);
    if (BigInt(budget.used_nusd) + BigInt(budget.reserved_nusd) + BigInt(reserve) > BigInt(budget.limit_nusd)) throw new Error("budget_exhausted");
    await enforceFastDetailsBudget(db, owner, reserve);
    const id = randomUUID();
    await db.query("UPDATE ai_budgets SET reserved_nusd=reserved_nusd+$2 WHERE id=$1", [budgetID, reserve]);
    await db.query(`INSERT INTO ai_jobs(id,owner,request_hash,stage,model,pricing_version,budget_id,state,reserve_nusd,workload_type,reasoning_effort)
      VALUES($1,$2,$3,$4,$9,$5,$6,'queued',$7,$8,$10)`, [id,owner,hash,payload.stage,jobPricingVersion,budgetID,reserve,workloadType(payload.workload_type),model,effort]);
    // Keep the original request hash so polling, retries and cancellation agree.
    await db.query("INSERT INTO ai_payloads(job_id,payload) VALUES($1,$2)", [id,jsonbPayload(payload)]);
    return { id, state: "queued",reused:false };
}
export async function claim(id?: string) {
  return transaction(async db => {
    const job = (await db.query(`SELECT j.* FROM ai_jobs j JOIN ai_payloads p ON p.job_id=j.id
      WHERE j.state='queued' AND p.expires_at>now() AND ($1::uuid IS NULL OR j.id=$1::uuid)
      AND ($1::uuid IS NOT NULL OR j.stage NOT IN ('whole-history-generation','whole-history-overview','whole-history-unit-extraction','whole-history-unit-verification'))
      ORDER BY j.created_at FOR UPDATE OF j SKIP LOCKED LIMIT 1`,[id ?? null])).rows[0];
    if (!job) return null;
    await db.query("UPDATE ai_jobs SET state='running',started_at=now() WHERE id=$1", [job.id]);
    const payload = (await db.query("SELECT payload FROM ai_payloads WHERE job_id=$1", [job.id])).rows[0].payload;
    return { ...job, payload: payload as Payload };
  });
}
export async function settle(id: string, state: "completed"|"incomplete"|"uncertain", usage?: Usage, output?: string, providerID?: string, diagnostics?: ResponseDiagnostics) {
  await transaction(async db => {
    const job = (await db.query("SELECT * FROM ai_jobs WHERE id=$1 FOR UPDATE", [id])).rows[0];
    if (!job || job.state !== "running") return;
    const servedStandard = diagnostics?.providerServiceTier === "default" || diagnostics?.providerServiceTier === "standard";
    const settledPricingVersion = job.pricing_version === lunaFastPricingVersion && servedStandard
      ? pricingVersion : job.pricing_version;
    const cost = estimate(job.model, usage, settledPricingVersion);
    // Missing/invalid usage remains an unresolved charge with the full reservation held.
    const finalState = cost === null ? "uncertain" : state;
    if (cost !== null) await db.query(`UPDATE ai_budgets SET reserved_nusd=reserved_nusd-$2,
      used_nusd=used_nusd+$3 WHERE id=$1`, [job.budget_id,job.reserve_nusd,cost]);
    await db.query(`UPDATE ai_jobs SET state=$2,cost_nusd=$3,input_tokens=$4,output_tokens=$5,cached_tokens=$6,
      provider_id=$7,finished_at=now() WHERE id=$1`,
      [id,finalState,cost,usage?.input_tokens ?? null,usage?.output_tokens ?? null,
        usage?.input_tokens_details?.cached_tokens ?? null,providerID ?? null]);
    if (output || diagnostics) await db.query("UPDATE ai_payloads SET result=$2 WHERE job_id=$1 AND expires_at>now()", [id,{...(output ? {output} : {}), ...(diagnostics ? {diagnostics} : {})}]);
  });
}
export async function cancel(owner: string, id: string) {
  await transaction(async db => {
    const job = (await db.query("SELECT * FROM ai_jobs WHERE owner=$1 AND id=$2 FOR UPDATE",[owner,id])).rows[0];
    if (!job || job.state !== "queued") return; // An already dispatched request can still incur charges.
    await db.query("UPDATE ai_jobs SET state='cancelled',cost_nusd=0,finished_at=now() WHERE id=$1",[id]);
    await db.query("UPDATE ai_budgets SET reserved_nusd=reserved_nusd-$2 WHERE id=$1",[job.budget_id,job.reserve_nusd]);
    await db.query("DELETE FROM ai_payloads WHERE job_id=$1",[id]);
  });
}
export async function cancelPayload(owner:string,payload:Payload) {
  const job=await transaction(async db=>{
    const budgetID=process.env.AI_BUDGET_ID;
    if(!(await db.query('SELECT id FROM ai_budgets WHERE id=$1 FOR UPDATE',[budgetID])).rows.length) throw new Error('budget_unavailable');
    const {model,effort}=summaryModelPolicy(payload.stage);
    const hash=requestHash(owner,payload,model,effort);
    const prior=(await db.query('SELECT id,state FROM ai_jobs WHERE owner=$1 AND request_hash=$2',[owner,hash])).rows[0];
    if(prior) return prior;
    const id=randomUUID();
    await db.query(`INSERT INTO ai_jobs(id,owner,request_hash,stage,model,pricing_version,budget_id,state,reserve_nusd,cost_nusd,finished_at,reasoning_effort)
      VALUES($1,$2,$3,$4,$7,$5,$6,'cancelled',0,0,now(),$8)`,[id,owner,hash,payload.stage,pricingVersion,budgetID,model,effort]);
    return {id,state:'cancelled'};
  });
  await cancel(owner,job.id);
  return (await database().query('SELECT id,state FROM ai_jobs WHERE id=$1 AND owner=$2',[job.id,owner])).rows[0];
}
export async function cleanup() {
  await transaction(async db => {
    // Interrupted workers are NEVER automatically redispatched.
    await db.query("UPDATE ai_jobs SET state='uncertain',finished_at=now() WHERE state='running' AND started_at<now()-interval '5 minutes' AND (stage NOT IN ('whole-history-generation','whole-history-overview','whole-history-unit-extraction','whole-history-unit-verification') OR provider_id IS NULL OR NOT EXISTS (SELECT 1 FROM ai_payloads p WHERE p.job_id=ai_jobs.id AND p.expires_at>now()))");
    const expired = (await db.query(`SELECT j.* FROM ai_jobs j JOIN ai_payloads p ON p.job_id=j.id
      WHERE p.expires_at<=now() AND j.state='queued' FOR UPDATE OF j`)).rows;
    for (const job of expired) {
      await db.query("UPDATE ai_budgets SET reserved_nusd=reserved_nusd-$2 WHERE id=$1",[job.budget_id,job.reserve_nusd]);
      await db.query("UPDATE ai_jobs SET state='expired',finished_at=now() WHERE id=$1",[job.id]);
    }
    await db.query("DELETE FROM ai_payloads WHERE expires_at<=now()");
    // Story requests contain source text; use the same seven-day ceiling as job payloads.
    if ((await db.query("SELECT to_regclass('public.ai_story_operations') AS name")).rows[0].name) await db.query("UPDATE ai_story_operations SET request=NULL WHERE created_at<=now()-interval '7 days' AND request IS NOT NULL");
  });
}
