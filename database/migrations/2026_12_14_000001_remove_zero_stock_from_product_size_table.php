<?php

use Illuminate\Database\Migrations\Migration;
use Illuminate\Support\Facades\DB;

return new class extends Migration
{
    /**
     * Un talle sin stock se considera destildado: se eliminan las filas
     * existentes con stock <= 0. No es reversible (no se sabe qué talles
     * tenían fila), por eso down() no hace nada.
     */
    public function up(): void
    {
        DB::table('product_size')->where('stock', '<=', 0)->delete();
    }

    public function down(): void
    {
        //
    }
};
