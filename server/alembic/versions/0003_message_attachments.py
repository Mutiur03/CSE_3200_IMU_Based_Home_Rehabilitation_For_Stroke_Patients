"""messages: attachment columns (voice / video notes, files)

Revision ID: 0003
Revises: 0002
Create Date: 2026-11-30 00:00:00.000000

"""
from typing import Sequence, Union

from alembic import op
import sqlalchemy as sa

# revision identifiers, used by Alembic.
revision: str = '0003'
down_revision: Union[str, Sequence[str], None] = '0002'
branch_labels: Union[str, Sequence[str], None] = None
depends_on: Union[str, Sequence[str], None] = None


def upgrade() -> None:
    op.add_column('messages', sa.Column('file_key', sa.String(64), nullable=True))
    op.add_column('messages', sa.Column('file_name', sa.String(200), nullable=True))
    op.add_column('messages', sa.Column('file_type', sa.String(100), nullable=True))
    op.add_column('messages', sa.Column('file_size', sa.BigInteger(), nullable=True))


def downgrade() -> None:
    for c in ('file_size', 'file_type', 'file_name', 'file_key'):
        op.drop_column('messages', c)
