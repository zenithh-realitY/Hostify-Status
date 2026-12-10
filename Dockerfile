# syntax=docker/dockerfile:1
FROM python:3.12-slim
WORKDIR /app
RUN pip install --no-cache-dir "discord.py>=2.5,<3" "aiohttp>=3.10,<4"
RUN cat > /app/bot.py <<'PYCODE'
import os
import time
import asyncio
from datetime import datetime, timezone
import aiohttp
import discord
from discord.ext import tasks

URL = 'https://hostifybot.up.railway.app/'
CHANNEL = int(os.environ['STATUS_CHANNEL_ID'])
GUILD_ID = os.environ.get('DISCORD_GUILD_ID')

class StatusBot(discord.Client):
    def __init__(self):
        super().__init__(intents=discord.Intents.default())
        self.tree = discord.app_commands.CommandTree(self)
        self.total = self.successes = 0
        self.last = self.announced = None
        self.failures = 0
        self.session = None
        self.started = time.monotonic()

    async def setup_hook(self):
        self.session = aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=8))
        if GUILD_ID:
            guild = discord.Object(id=int(GUILD_ID))
            self.tree.copy_global_to(guild=guild)
            await self.tree.sync(guild=guild)
        else:
            await self.tree.sync()
        self.monitor.start()

    async def close(self):
        self.monitor.cancel()
        if self.session:
            await self.session.close()
        await super().close()

    async def probe(self):
        start = time.monotonic()
        try:
            async with self.session.get(URL, allow_redirects=True) as r:
                return (200 <= r.status < 300, r.status, round((time.monotonic()-start)*1000))
        except (aiohttp.ClientError, asyncio.TimeoutError):
            return (False, None, None)

    def report(self, result, title=None):
        online, code, ms = result
        e = discord.Embed(title=title or ('🟢 Hostify Online' if online else '🔴 Hostify Unreachable'), color=discord.Color.green() if online else discord.Color.red(), url=URL, timestamp=datetime.now(timezone.utc))
        e.add_field(name='Website', value=URL, inline=False)
        e.add_field(name='HTTP status', value=str(code) if code is not None else 'No response')
        e.add_field(name='Response time', value=f'{ms} ms' if ms is not None else 'Unavailable')
        e.add_field(name='Successful checks', value=f'{self.successes/self.total*100:.2f}% ({self.successes}/{self.total})' if self.total else 'No scheduled checks yet', inline=False)
        e.set_footer(text='Checks every 60 seconds • Statistics since bot restart')
        return e

    @tasks.loop(seconds=60)
    async def monitor(self):
        result = await self.probe()
        self.last = result
        self.total += 1
        self.successes += int(result[0])
        self.failures = 0 if result[0] else self.failures + 1
        online = result[0]
        if not online and self.failures < 2:
            return
        if self.announced == online:
            return
        title = ('🟢 Hostify recovered' if self.announced is False else '🟢 Hostify online') if online else '🔴 Hostify outage detected'
        try:
            channel = self.get_channel(CHANNEL) or await self.fetch_channel(CHANNEL)
            await channel.send(embed=self.report(result, title))
            self.announced = online
        except (discord.HTTPException, AttributeError) as e:
            print(f'Status message failed: {e}', flush=True)

    @monitor.before_loop
    async def before_monitor(self):
        await self.wait_until_ready()

bot = StatusBot()

@bot.tree.command(name='status', description='Check the Hostify website right now')
async def status(interaction: discord.Interaction):
    await interaction.response.defer(thinking=True)
    result = await bot.probe()
    await interaction.followup.send(embed=bot.report(result))

bot.run(os.environ['DISCORD_TOKEN'])
PYCODE
CMD ["python", "-u", "/app/bot.py"]
