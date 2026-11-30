import { reservation } from './pricing';

// Extraction includes both reasoning and the complete structured fact list.
// Keep other stages unchanged; callers cannot select this limit.
export function outputTokenLimit(model: string, stage: string): number {
  if (model === 'gpt-6-luna' && stage === 'whole-history-unit-extraction') return 12_000;
  if (model === 'gpt-6-luna' && stage === 'whole-history-unit-verification') return 8_000;
  // Checked summary merges carry structured metadata and source references.
  if (model === 'gpt-6-luna' && stage === 'whole-history-overview') return 16_000;
  if (model === 'gpt-6-luna' && stage === 'whole-history-generation') return 64_000;
  return model === 'gpt-6-luna' && stage === 'extraction' ? 10_000 : 6_000;
}

// A worker upgrade must not enlarge requests already queued under a smaller
// reservation. The persisted reservation pins the safe limit for those jobs.
export function reservedOutputTokenLimit(model: string, stage: string, reserved: string | number, version?: string): number {
  const desired = outputTokenLimit(model, stage);
  if (BigInt(reserved) >= BigInt(reservation(model, desired, version))) return desired;
  if (BigInt(reserved) >= BigInt(reservation(model, 6_000, version))) return 6_000;
  throw new Error('insufficient_output_reservation');
}
