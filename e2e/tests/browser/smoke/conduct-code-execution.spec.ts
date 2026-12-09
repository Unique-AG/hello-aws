import { test, expect } from '@playwright/test';
import { config } from '../../../config';
import { getBrowserUserToken } from '../../../auth/token';
import { deleteAssistant } from '../../../lib/chat';
import { TURN_TIMEOUT_MS, createConductSpace } from '../../../lib/conduct';

// The space is created with the browser user's token so that user can open it.
// Card and fold test ids are from the canonical suite's page objects.
const FILE_NAME = 'conduct-ce-smoke.txt';
test('@smoke @conduct browser — Conduct renders a code-execution card', async ({ page }) => {
  test.setTimeout(TURN_TIMEOUT_MS + 2 * 60_000);
  const token = getBrowserUserToken();
  const { spaceId } = await createConductSpace(token, `smoke-conduct-ui-${Date.now()}`);
  try {
    await page.goto(`${config.chatAppURL}/space/${spaceId}`);

    const input = page.getByTestId('chat-text-field');
    await expect(input).toBeVisible({ timeout: 30_000 });
    await input.fill(
      `Using code execution, create a UTF-8 text file named "${FILE_NAME}" containing exactly ` +
        '"conduct ce smoke ready" with no extra text in the file. Return only the generated file and ' +
        'create no other files.',
    );
    await page.getByTestId('send-message-button').click();

    const answer = page.getByTestId('answer-1');

    // The file card sits in the final answer, so it also marks the turn as done.
    await expect(answer.getByRole('button', { name: FILE_NAME })).toBeVisible({
      timeout: TURN_TIMEOUT_MS,
    });

    // 2026.50.0 folds the pre-answer steps behind "Worked for …", collapsed by
    // default, so the card is not rendered until the fold is opened.
    const toggle = answer
      .getByTestId('turn-steps-accordion')
      .locator('[data-slot="turn-steps-accordion-toggle"]');
    await expect(toggle).toBeVisible();
    if ((await toggle.getAttribute('aria-expanded')) !== 'true') {
      await toggle.click();
    }
    await expect(toggle).toHaveAttribute('aria-expanded', 'true');

    // Each step inside the fold is its own accordion, also collapsed, and the
    // card is in one of them. The labels vary per run, so open them all.
    const segments = answer.getByTestId('segment-accordion-toggle');
    await expect(segments.first()).toBeVisible();
    for (let i = 0; i < (await segments.count()); i++) {
      const segment = segments.nth(i);
      if ((await segment.getAttribute('aria-expanded')) !== 'true') {
        await segment.click();
      }
    }

    await expect(answer.getByTestId('code-exec-content-switch').first()).toBeVisible();
    await expect(answer.getByTestId('code-exec-code-switch').first()).toBeVisible();
    await expect(answer).not.toContainText(/unexpected error/i);
  } finally {
    await deleteAssistant(token, spaceId);
  }
});
