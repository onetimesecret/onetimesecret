// PUT /api/organizations/:extid/sharing-policy
import { sharingPolicySchema } from '@/schemas/contracts/sharing-policy';
import { z } from 'zod';

export const updateSharingPolicyRequestSchema = z.object({
  sharing_policy: sharingPolicySchema,
  // Omitted for unconditional replacements, null for an explicit repair.
  base_sharing_policy: sharingPolicySchema.nullable().optional(),
});
