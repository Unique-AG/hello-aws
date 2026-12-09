import { test, expect } from '@playwright/test';
import { config } from '../../../config';
import { getBrowserUserToken } from '../../../auth/token';
import { deleteAssistant } from '../../../lib/chat';
import { TURN_TIMEOUT_MS, createConductSpace } from '../../../lib/conduct';

// The space is created with the browser user's token so that user can open it.
// Card test ids and the two-shape branch below follow the canonical suite's
// code-execution page object.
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

    // Two card shapes ship behind a flag: the redesigned generated-file card,
    // which carries its views in the side panel, and the older inline card,
    // which has them as tabs. Wait for whichever this build renders.
    const fileCard = answer.getByTestId('file-card-action').first();
    const inlineSwitch = answer.getByTestId('code-exec-content-switch').first();
    await expect(fileCard.or(inlineSwitch)).toBeVisible({ timeout: TURN_TIMEOUT_MS });

    if (await fileCard.isVisible()) {
      await fileCard.click();
      const panel = page.getByTestId('split-view-sidebar');
      await expect(panel.getByTestId('code-exec-content-switch').first()).toBeVisible();
      await expect(panel.getByTestId('code-exec-code-switch').first()).toBeVisible();
    } else {
      await expect(inlineSwitch).toBeVisible();
      await expect(answer.getByTestId('code-exec-code-switch').first()).toBeVisible();
    }

    await expect(answer).toContainText(FILE_NAME);
    await expect(answer).not.toContainText(/unexpected error/i);
  } finally {
    await deleteAssistant(token, spaceId);
  }
});
